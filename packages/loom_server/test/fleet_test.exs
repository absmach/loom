defmodule Loom.Server.FleetTest do
  use ExUnit.Case, async: false
  alias Loom.Client.Worker, as: W
  alias Loom.Client.Worker.Runtime

  defmodule Policy do
    def authorize(action, context, _, %{table: table}),
      do: if(:ets.member(table, {context.actor.id, action}), do: :deny, else: :allow)
  end

  defmodule Local do
    def execute(e, _), do: Loom.Operation.result(e, :completed, %{"local" => true})
  end

  defmodule Adapter do
    def execute(e, control, %{owner: owner, effects: table}) do
      true = Runtime.allowed?(control)
      id = e["operation_id"]
      send(owner, {:executed, id, self(), control})
      mode = e["input"]["workflow"]["mode"]

      if mode in ["effect_then_hold", "crash"] do
        true = :ets.insert_new(table, {id, result(e)})
        send(owner, {:effect, id})
      end

      case mode do
        "wait" ->
          receive do
            :finish ->
              result(e)

            {:loom_worker_cancel, _} ->
              send(owner, {:cleaned, id})
              %{result(e) | "outcome" => "cancelled"}
          end

        "effect_then_hold" ->
          receive do
            :finish -> result(e)
          end

        "crash" ->
          raise "fixture callback loss"

        _ ->
          result(e)
      end
    end

    def recover(e, %{effects: table, owner: owner}) do
      send(owner, {:recovered, e["operation_id"]})

      case :ets.lookup(table, e["operation_id"]) do
        [{_, r}] -> r
        _ -> :unknown
      end
    end

    defp result(e),
      do: %{
        "outcome" => "completed",
        "output" => %{"value" => e["operation"]},
        "receipt_ref" => "fixture:" <> e["operation_id"]
      }
  end

  setup do
    table = :ets.new(:fleet_policy, [:public])
    effects = :ets.new(:fleet_effects, [:public])
    fixture = Loom.Testing.fixture()
    remote = %{fixture | name: "remote", steps: [hd(fixture.steps)]}
    chain = %{fixture | name: "chain", steps: Enum.take(fixture.steps, 2)}
    local = %{remote | name: "local", steps: [%{hd(remote.steps) | operation: "fixture.local"}]}
    entry = %{module: Local, options: %{}, effect: :idempotent_mutation, dispatch: :remote}

    options = [
      id: "fleet-#{System.unique_integer([:positive])}",
      name: __MODULE__.Instance,
      storage: Loom.ServerTestStorage.storage(),
      capacity: %{max_workers: 1},
      remote: %{max_outstanding: 2, recovery: :reattach, cancel_grace_ms: 8000},
      authorization: %{module: Policy, options: %{table: table}},
      operations: %{
        {"fixture.draft", "1"} => entry,
        {"fixture.review", "1"} => entry,
        {"fixture.local", "1"} => %{module: Local, options: %{}, effect: :read_only}
      }
    ]

    start_supervised!({Loom, options})

    definitions = %{
      {"remote", "1"} => remote,
      {"chain", "1"} => chain,
      {"local", "1"} => local,
      {"remote-hold", "1"} =>
        remote |> Map.put(:name, "remote-hold") |> Map.put(:admission_policy, :suspend)
    }

    server =
      start_supervised!(
        {Loom.Server,
         [
           instance: __MODULE__.Instance,
           workflows: definitions,
           http: [port: 0],
           authenticate: fn token ->
             {:ok,
              %{
                context: context(token),
                workflows: Map.keys(definitions),
                roles: if(token == "app", do: [:application], else: [:worker])
              }}
           end
         ]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    app = %{url: "http://127.0.0.1:#{port}", token: "app"}
    directory = Path.join(System.tmp_dir!(), "loom-worker-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(directory) end)

    %{
      app: app,
      worker: %{app | token: "worker"},
      options: options,
      directory: directory,
      effects: effects,
      table: table
    }
  end

  test "global scoped discovery, operation routing and separate finite remote admission", c do
    first = submit(c, "remote", "one")
    second = submit(c, "remote", "two")

    eventually(fn ->
      case discover(c) do
        {:ok, %{"attempts" => items}} when length(items) == 2 -> items
        _ -> false
      end
    end)

    assert {:ok, %{"attempts" => []}} = W.discover(%{c.worker | token: "other"}, filters())

    assert {:ok, %{"attempts" => []}} =
             W.discover(c.worker, %{
               "operations" => [%{"operation" => "fixture.review", "version" => "1"}]
             })

    assert {:error, %{status: 403}} = W.discover(c.app, filters())
    local = submit(c, "local", "local")
    await(local, :completed)
    third = submit(c, "remote", "three")
    await(third, :failed)
    held = submit(c, "remote-hold", "held")
    await(held, :suspended)
    {:ok, %{"admission_hold" => %{"holds" => [hold]}}} = Loom.Client.get(c.app, held)
    assert hold["reason"] == "remote_limit_reached"
    assert hold["current_reason"] == "remote_limit_reached"
    assert {:ok, %{"status" => "running"}} = Loom.Client.get(c.app, first)
    assert {:ok, %{"status" => "running"}} = Loom.Client.get(c.app, second)

    {:ok, %{"attempts" => [_], "after_id" => cursor, "scan_complete" => false}} =
      W.discover(c.worker, Map.put(filters(), "limit", 1))

    assert {:ok, %{"attempts" => [_]}} =
             W.discover(c.worker, Map.merge(filters(), %{"limit" => 1, "after_id" => cursor}))
  end

  test "supervised workers discover and finish dependencies without supplied workflow IDs", c do
    start_runtime(c)
    id = submit(c, "chain", "chain")
    await(id, :completed)
    assert_receive {:executed, first, _, _}
    assert_receive {:executed, second, _, _}
    refute first == second
    eventually(fn -> Runtime.status(__MODULE__.Runtime).retained == 0 end)
  end

  test "worker restart inspects a journaled effect instead of executing it twice", c do
    start_runtime(c)
    id = submit(c, "remote", "recover", "effect_then_hold")
    assert_receive {:effect, attempt}, 5000
    stop_supervised!(__MODULE__.Runtime)
    start_runtime(c)
    await(id, :completed)
    assert_receive {:recovered, ^attempt}, 5000
    assert :ets.info(c.effects, :size) == 1
    assert_received {:executed, ^attempt, _, _}
    refute_receive {:executed, ^attempt, _, _}, 100
  end

  test "callback crash stays blocked until explicit receipt inspection", c do
    start_runtime(c)
    id = submit(c, "remote", "crash", "crash")
    assert_receive {:effect, attempt}, 5000
    eventually(fn -> Runtime.status(__MODULE__.Runtime).blocked == 1 end)
    assert {:ok, %{"status" => "running"}} = Loom.Client.get(c.app, id)
    :ok = Runtime.retry_blocked(__MODULE__.Runtime)
    await(id, :completed)
    assert_receive {:recovered, ^attempt}, 5000
    assert :ets.info(c.effects, :size) == 1
  end

  test "cooperative cancellation settles only after observed adapter cleanup", c do
    start_runtime(c)
    id = submit(c, "remote", "cancel", "wait")
    assert_receive {:executed, attempt, _, control}, 5000
    assert Runtime.allowed?(control)
    {:ok, snapshot} = Loom.Client.get(c.app, id)

    {:ok, _} =
      Loom.Client.cancel(c.app, id, %{
        "command_id" => "cancel",
        "expected_revision" => snapshot["revision"],
        "reason" => "test"
      })

    await(id, :cancelled, 10_000)
    assert_receive {:cleaned, ^attempt}
    refute Runtime.allowed?(control)
    {:ok, details} = Loom.Client.attempt(c.app, id, "draft", attempt)
    assert details["status"] == "cancelled"
  end

  @tag :postgres
  test "coordinator restart reattaches the same live attempt without explicit resume", c do
    id = submit(c, "remote", "restart")
    command = manual(c, id)
    {:ok, _} = W.start(c.worker, command)
    stop_supervised!({Loom.Instance, c.options[:id]})
    start_supervised!({Loom, c.options})
    assert {:ok, _} = W.heartbeat(c.worker, Map.put(command, "sequence", 1))

    result =
      Map.merge(command, %{"outcome" => "completed", "output" => %{}, "receipt_ref" => "fixture"})

    assert {:ok, %{"requires_reconciliation" => false}} = W.complete(c.worker, result)
    await(id, :completed)
    {:ok, snapshot} = Loom.Client.get(c.app, id)
    assert hd(snapshot["steps"])["attempt_count"] == 1
    assert {:ok, %{"events" => events}} = Loom.Client.events(c.app, id)
    assert Enum.any?(events, &(&1["type"] == "workflow_reattached"))
  end

  @tag :postgres
  test "revoked reattachment permission preserves explicit recovery", c do
    id = submit(c, "remote", "revoked")
    command = manual(c, id)
    {:ok, _} = W.start(c.worker, command)
    :ets.insert(c.table, {{"app", :reattach}, true})
    stop_supervised!({Loom.Instance, c.options[:id]})
    start_supervised!({Loom, c.options})
    await(id, :suspended)

    assert {:ok, %{"requires_reconciliation" => true}} =
             W.complete(
               c.worker,
               Map.merge(command, %{
                 "outcome" => "completed",
                 "output" => %{},
                 "receipt_ref" => "fixture"
               })
             )
  end

  @tag :postgres
  test "expired remote leases cannot reattach or release their reservation", c do
    id = submit(c, "remote", "expired-restart")
    command = manual(c, id)
    {:ok, _} = W.start(c.worker, command)
    stop_supervised!({Loom.Instance, c.options[:id]})
    Process.sleep(30_100)
    start_supervised!({Loom, c.options})
    await(id, :suspended)
    {:ok, details} = Loom.Client.attempt(c.app, id, "draft", command["attempt_id"])
    assert details["status"] == "uncertain"
    refute_reattached(c, id)
    second = submit(c, "remote", "after-expiry")

    eventually(fn ->
      match?({:ok, %{"attempts" => [_]}}, W.pending(c.worker, %{"workflow_id" => second}))
    end)

    third = submit(c, "remote", "still-held")
    await(third, :failed)
  end

  @tag :postgres
  test "changed operation contract preserves explicit recovery", c do
    id = submit(c, "remote", "changed-contract")
    command = manual(c, id)
    {:ok, _} = W.start(c.worker, command)
    stop_supervised!({Loom.Instance, c.options[:id]})

    ops =
      Map.update!(
        c.options[:operations],
        {"fixture.draft", "1"},
        &Map.put(&1, :effect, :read_only)
      )

    start_supervised!({Loom, Keyword.put(c.options, :operations, ops)})
    await(id, :suspended)
    refute_reattached(c, id)
  end

  @tag :postgres
  test "host can disable previously opted-in reattachment", c do
    id = submit(c, "remote", "disabled-reattach")
    manual(c, id)
    stop_supervised!({Loom.Instance, c.options[:id]})
    remote = %{c.options[:remote] | recovery: :explicit}
    start_supervised!({Loom, Keyword.put(c.options, :remote, remote)})
    await(id, :suspended)
    refute_reattached(c, id)
  end

  defp refute_reattached(c, id) do
    {:ok, %{"events" => events}} = Loom.Client.events(c.app, id)
    refute Enum.any?(events, &(&1["type"] == "workflow_reattached"))
  end

  defp start_runtime(c) do
    start_supervised!(
      {Runtime,
       [
         name: __MODULE__.Runtime,
         client: c.worker,
         directory: c.directory,
         concurrency: 2,
         operations:
           Map.new(
             ["fixture.draft", "fixture.review"],
             &{{&1, "1"}, {Adapter, %{owner: self(), effects: c.effects}}}
           )
       ]}
    )
  end

  defp manual(c, id) do
    attempt =
      eventually(fn ->
        case W.pending(c.worker, %{"workflow_id" => id}) do
          {:ok, %{"attempts" => [a]}} -> a
          _ -> false
        end
      end)

    identity = %{
      "workflow_id" => id,
      "attempt_id" => attempt["attempt_id"],
      "claim_id" => "manual"
    }

    {:ok, _} = W.claim(c.worker, identity)
    identity
  end

  defp submit(c, workflow, command, mode \\ "normal") do
    {:ok, %{"workflow_id" => id}} =
      Loom.Client.submit(c.app, %{
        "command_id" => command,
        "host_run_id" => command,
        "workflow" => workflow,
        "version" => "1",
        "input" => %{"mode" => mode}
      })

    id
  end

  defp discover(c), do: W.discover(c.worker, filters())
  defp filters, do: %{"operations" => [%{"operation" => "fixture.draft", "version" => "1"}]}

  defp await(id, status, timeout \\ 5000),
    do:
      assert(
        {:ok, _} =
          Loom.Testing.await_status(__MODULE__.Instance, context("app"), id, status,
            timeout: timeout
          )
      )

  defp eventually(fun, n \\ 500)
  defp eventually(_, 0), do: flunk("fleet condition timed out")

  defp eventually(fun, n) do
    case fun.() do
      false ->
        Process.sleep(10)
        eventually(fun, n - 1)

      value ->
        value
    end
  end

  defp context(actor),
    do: %{
      schema_version: 1,
      scope: %{
        application: if(actor == "other", do: "other", else: "app"),
        tenant: "test",
        resource: "runs"
      },
      actor: %{id: actor, authority_ref: actor}
    }
end
