defmodule Loom.Server.WorkerTest do
  use ExUnit.Case, async: false
  alias Loom.Client.Worker, as: W

  defmodule Policy do
    def authorize(action, context, _, %{table: table}) do
      if :ets.member(table, {context.actor.id, action}), do: :deny, else: :allow
    end
  end

  defmodule NeverExecute do
    def execute(_, _), do: raise("remote dispatch invoked local executor")
  end

  setup do
    table = :ets.new(:worker_policy, [:public])
    entry = %{module: NeverExecute, options: %{}, effect: :idempotent_mutation, dispatch: :remote}

    options = [
      id: "worker-#{System.unique_integer([:positive])}",
      name: __MODULE__.Instance,
      storage: Loom.ServerTestStorage.storage(),
      authorization: %{module: Policy, options: %{table: table}},
      operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}
    ]

    start_supervised!({Loom, options})

    server =
      start_supervised!(
        {Loom.Server,
         [
           instance: __MODULE__.Instance,
           workflows: %{{"draft-review", "1"} => Loom.Testing.fixture()},
           http: [port: 0],
           authenticate: fn token ->
             if token in ["app", "worker", "other-worker", "other-scope"] do
               {:ok,
                %{
                  context: context(token),
                  workflows: [{"draft-review", "1"}],
                  roles: if(token == "app", do: [:application], else: [:worker])
                }}
             else
               :error
             end
           end
         ]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    app = %{url: "http://127.0.0.1:#{port}", token: "app"}
    worker = %{app | token: "worker"}

    {:ok, %{"workflow_id" => id}} =
      Loom.Client.submit(app, %{
        "command_id" => "submit",
        "workflow" => "draft-review",
        "version" => "1",
        "host_run_id" => "host",
        "input" => %{}
      })

    %{app: app, worker: worker, id: id, table: table, options: options}
  end

  test "worker-only identity, continuous dependencies and exact command replay", c do
    assert {:error, %{status: 403}} = W.pending(c.app, %{"workflow_id" => c.id})
    assert {:error, %{status: 403}} = Loom.Client.get(c.worker, c.id)
    assert {:error, %{status: 403}} = Loom.Client.submit(c.worker, %{})

    assert {:ok, %{"methods" => [], "worker_methods" => methods}} =
             Loom.Client.capabilities(c.worker)

    assert length(methods) == 15

    assert {:error, %{status: 404}} =
             W.pending(%{c.worker | token: "other-scope"}, %{"workflow_id" => c.id})

    first = claim(c)
    assert {:ok, receipt} = W.claim(c.worker, first)
    assert receipt["envelope"]["generation"] == 1
    assert {:ok, ^receipt} = W.claim(c.worker, first)
    assert {:error, %{status: 409}} = W.claim(c.worker, %{first | "claim_id" => "different"})
    assert {:error, %{status: 409}} = W.start(%{c.worker | token: "other-worker"}, first)
    assert {:error, %{status: 422}} = W.complete(c.worker, completion(first))
    assert {:ok, started} = W.start(c.worker, first)

    assert {:error, %{status: 422}} =
             W.complete(c.worker, Map.put(completion(first), "generation", 2))

    assert {:ok, ^started} = W.start(c.worker, first)
    beat = Map.put(first, "sequence", 2)
    assert {:ok, heartbeat} = W.heartbeat(c.worker, beat)
    assert {:ok, ^heartbeat} = W.heartbeat(c.worker, beat)
    assert {:error, %{status: 409}} = W.heartbeat(c.worker, %{beat | "sequence" => 1})
    assert {:ok, done} = W.complete(c.worker, completion(first))
    assert {:ok, ^done} = W.complete(c.worker, completion(first))

    assert {:error, %{status: 409}} =
             W.complete(c.worker, Map.put(completion(first), "output", %{"changed" => true}))

    second = claim(c)
    refute first["attempt_id"] == second["attempt_id"]
    assert {:ok, _} = W.start(c.worker, second)
    assert {:ok, _} = W.complete(c.worker, Map.put(completion(second), "output", nil))

    assert {:ok, _} =
             Loom.Testing.await_status(
               __MODULE__.Instance,
               context("app"),
               c.id,
               :waiting_for_approval
             )

    assert {:ok, %{"attempts" => []}} = W.pending(c.worker, %{"workflow_id" => c.id})
  end

  test "revocation also rejects receipt replay and context injection", c do
    command = claim(c)
    :ets.insert(c.table, {{"worker", :worker_claim}, true})
    assert {:error, %{status: 403}} = W.claim(c.worker, command)
    assert {:error, %{status: 422}} = W.start(c.worker, Map.put(command, "scope", %{}))
    assert {:ok, _} = W.start(c.worker, command)
    :ets.insert(c.table, {{"app", :execute}, true})
    assert {:error, %{status: 403}} = W.start(c.worker, command)
    assert {:error, %{status: 403}} = W.heartbeat(c.worker, Map.put(command, "sequence", 1))
  end

  test "cancel preserves uncertainty, instructs worker and keeps late completion for inspection",
       c do
    command = claim(c)
    assert {:ok, _} = W.start(c.worker, command)
    {:ok, snapshot} = Loom.Client.get(c.app, c.id)

    assert {:ok, _} =
             Loom.Client.cancel(c.app, c.id, %{
               "command_id" => "cancel",
               "expected_revision" => snapshot["revision"],
               "reason" => "test"
             })

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), c.id, :suspended)

    assert {:ok, %{"cancel_requested" => true}} =
             W.heartbeat(c.worker, Map.put(command, "sequence", 1))

    assert {:ok, %{"requires_reconciliation" => true}} = W.complete(c.worker, completion(command))
    assert {:ok, %{"status" => "suspended"}} = Loom.Client.get(c.app, c.id)
    assert {:ok, %{"completion_recorded" => true}} = W.status(c.worker, command)
    reconcile(c, command)
  end

  @tag timeout: 45_000
  test "expired worker lease never reassigns work or accepts live continuation", c do
    command = claim(c)
    assert {:ok, started} = W.start(c.worker, command)
    Process.sleep(max(1, started["lease_until_unix_ms"] - System.system_time(:millisecond) + 30))

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), c.id, :suspended)

    assert {:error, %{status: 409}} = W.heartbeat(c.worker, Map.put(command, "sequence", 1))
    assert {:error, %{status: 409}} = W.claim(c.worker, %{command | "claim_id" => "replacement"})
    assert {:ok, %{"requires_reconciliation" => true}} = W.complete(c.worker, completion(command))
    assert {:ok, %{"status" => "suspended"}} = Loom.Client.get(c.app, c.id)
    reconcile(c, command)
  end

  @tag :postgres
  test "restart retains claims and completions without redispatch", c do
    command = claim(c)
    assert {:ok, started} = W.start(c.worker, command)
    stop_supervised!({Loom.Instance, c.options[:id]})
    start_supervised!({Loom, c.options})

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), c.id, :suspended)

    assert {:ok, ^started} = W.start(c.worker, command)
    assert {:ok, receipt} = W.complete(c.worker, completion(command))
    assert receipt["requires_reconciliation"]
    stop_supervised!({Loom.Instance, c.options[:id]})
    start_supervised!({Loom, c.options})
    assert {:ok, ^receipt} = W.complete(c.worker, completion(command))
    assert {:ok, %{"attempts" => []}} = W.pending(c.worker, %{"workflow_id" => c.id})
    reconcile(c, command)
    {:ok, snapshot} = Loom.Client.get(c.app, c.id)

    assert {:ok, _} =
             Loom.Client.resume(c.app, c.id, %{
               "command_id" => "resume",
               "expected_revision" => snapshot["revision"]
             })

    next = claim(c)
    refute next["attempt_id"] == command["attempt_id"]
  end

  defp reconcile(c, command) do
    {:ok, snapshot} = Loom.Client.get(c.app, c.id)

    assert {:ok, _} =
             Loom.Client.reconcile(c.app, c.id, %{
               "command_id" => "inspect",
               "expected_revision" => snapshot["revision"],
               "step_id" => "draft",
               "attempt_id" => command["attempt_id"]
             })

    eventually(fn ->
      case Loom.Client.attempt(c.app, c.id, "draft", command["attempt_id"]) do
        {:ok, %{"status" => "completed"}} -> true
        _ -> false
      end
    end)
  end

  defp claim(c) do
    attempt =
      eventually(fn ->
        case W.pending(c.worker, %{"workflow_id" => c.id}) do
          {:ok, %{"attempts" => [a | _]}} -> a
          _ -> false
        end
      end)

    command = %{
      "workflow_id" => c.id,
      "attempt_id" => attempt["attempt_id"],
      "claim_id" => "claim-" <> attempt["attempt_id"]
    }

    assert {:ok, _} = W.claim(c.worker, command)
    command
  end

  defp completion(command),
    do:
      Map.merge(command, %{
        "outcome" => "completed",
        "output" => %{"value" => "fixture"},
        "receipt_ref" => "fixture-receipt"
      })

  defp eventually(fun, tries \\ 300)
  defp eventually(_, 0), do: flunk("worker condition timed out")

  defp eventually(fun, tries) do
    case fun.() do
      false ->
        Process.sleep(10)
        eventually(fun, tries - 1)

      value ->
        value
    end
  end

  defp context(actor),
    do: %{
      schema_version: 1,
      scope: %{
        tenant: "test",
        application: if(actor == "other-scope", do: "other", else: "app"),
        resource: "runs"
      },
      actor: %{id: actor, authority_ref: actor}
    }
end
