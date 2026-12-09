# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.FleetTest do
  use ExUnit.Case, async: false
  alias Loom.Client.Worker, as: W
  alias Loom.Client.Worker.Runtime
  require Record
  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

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

      if e["traceparent"] do
        worker_parent = :loom_trace.capture()

        downstream =
          :loom_trace.span(true, :undefined, "fixture.downstream", :parent, fn ->
            :loom_trace.capture()
          end)

        send(owner, {:worker_trace, e["traceparent"], worker_parent, downstream})
      end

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

  setup tags do
    table = :ets.new(:fleet_policy, [:public])
    effects = :ets.new(:fleet_effects, [:public])
    fixture = Loom.Testing.fixture()

    fixture =
      if tags[:accounting],
        do: %{
          fixture
          | limits:
              Map.merge(
                fixture.limits,
                %{max_tokens: 10, max_cost_microunits: 1000}
              )
        },
        else: fixture

    remote = %{fixture | name: "remote", steps: [hd(fixture.steps)]}
    chain = %{fixture | name: "chain", steps: Enum.take(fixture.steps, 2)}
    local = %{remote | name: "local", steps: [%{hd(remote.steps) | operation: "fixture.local"}]}

    entry = %{
      module: Local,
      options: %{},
      effect: :idempotent_mutation,
      dispatch: :remote,
      reserve_microunits: 10
    }

    options = [
      id: "fleet-#{System.unique_integer([:positive])}",
      name: __MODULE__.Instance,
      storage: Loom.ServerTestStorage.storage(),
      tracing: tags[:tracing] == true,
      capacity: %{max_workers: 1},
      remote: %{max_outstanding: 2, recovery: :reattach, cancel_grace_ms: 8000},
      authorization: %{module: Policy, options: %{table: table}},
      operations: %{
        {"fixture.draft", "1"} => entry,
        {"fixture.review", "1"} => entry,
        {"fixture.local", "1"} => %{module: Local, options: %{}, effect: :read_only}
      }
    ]

    options =
      if tags[:accounting], do: Keyword.put(options, :budget_microunits, 1000), else: options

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
      tracing: tags[:tracing] == true,
      table: table
    }
  end

  @tag accounting: true
  test "stable calls reserve against attempt and token ceilings and settle exactly once", c do
    id = submit(c, "remote", "usage")
    identity = manual(c, id)
    assert {:ok, _} = W.start(c.worker, identity)

    first =
      Map.merge(identity, %{
        "call_id" => "provider-call-1",
        "max_microunits" => 6,
        "max_tokens" => 6
      })

    second = %{first | "call_id" => "provider-call-2", "max_microunits" => 4, "max_tokens" => 4}
    assert {:ok, receipt} = W.reserve_usage(c.worker, first)
    assert {:ok, ^receipt} = W.reserve_usage(c.worker, first)
    assert {:error, _} = W.reserve_usage(c.worker, %{first | "max_microunits" => 5})
    assert {:error, _} = W.reserve_usage(c.worker, %{second | "max_tokens" => 5})
    assert {:error, _} = W.reserve_usage(c.worker, %{second | "max_microunits" => 5})
    assert {:ok, _} = W.reserve_usage(c.worker, second)

    report1 =
      Map.merge(identity, %{
        "call_id" => first["call_id"],
        "microunits" => 3,
        "tokens" => 4,
        "receipt_ref" => "provider-receipt-1"
      })

    report2 = %{
      report1
      | "call_id" => second["call_id"],
        "microunits" => 4,
        "tokens" => 2,
        "receipt_ref" => "provider-receipt-2"
    }

    assert {:ok, _} = W.capture_usage(c.worker, report2)
    assert {:ok, recorded} = W.capture_usage(c.worker, report1)
    assert {:ok, ^recorded} = W.capture_usage(c.worker, report1)
    assert {:error, _} = W.capture_usage(c.worker, %{report1 | "microunits" => 2})
    assert {:error, _} = W.capture_usage(c.worker, %{report1 | "call_id" => "never-reserved"})

    assert {:ok, _} =
             W.complete(
               c.worker,
               Map.merge(identity, %{
                 "outcome" => "completed",
                 "output" => %{},
                 "receipt_ref" => "operation",
                 "usage_microunits" => 0
               })
             )

    await(id, :completed)
    {:ok, %{"steps" => [step]}} = Loom.Client.get(c.app, id)
    assert hd(step["attempts"])["budget"]["usage_microunits"] == 7
    assert {:error, _} = W.reserve_usage(c.worker, %{first | "call_id" => "too-late"})
  end

  @tag accounting: true
  test "unresolved calls keep liability after completion; late overruns are captured", c do
    id = submit(c, "remote", "late-usage")
    identity = manual(c, id)
    assert {:ok, _} = W.start(c.worker, identity)

    assert {:ok, _} =
             W.reserve_usage(
               c.worker,
               Map.merge(
                 identity,
                 %{"call_id" => "late-call", "max_microunits" => 10, "max_tokens" => 10}
               )
             )

    assert {:ok, _} =
             W.complete(
               c.worker,
               Map.merge(identity, %{
                 "outcome" => "completed",
                 "output" => %{},
                 "receipt_ref" => "operation",
                 "usage_microunits" => 0
               })
             )

    await(id, :completed)
    {:ok, %{"steps" => [step]}} = Loom.Client.get(c.app, id)
    assert hd(step["attempts"])["budget"]["status"] == "reserved"
    {:ok, before_check} = Loom.Client.get(c.app, id)

    {:ok, _} =
      Loom.Client.reconcile(c.app, id, %{
        "command_id" => "check-unknown-usage",
        "expected_revision" => before_check["revision"],
        "step_id" => "draft",
        "attempt_id" => identity["attempt_id"]
      })

    eventually(fn ->
      {:ok, detail} = Loom.Client.attempt(c.app, id, "draft", identity["attempt_id"])
      detail["reconciliation"]["status"] == "checked"
    end)

    {:ok, %{"steps" => [checked]}} = Loom.Client.get(c.app, id)
    assert hd(checked["attempts"])["budget"]["status"] == "reserved"

    report =
      Map.merge(identity, %{
        "call_id" => "late-call",
        "microunits" => 14,
        "tokens" => 12,
        "receipt_ref" => "overrun-evidence"
      })

    assert {:ok, _} = W.capture_usage(c.worker, report)
    {:ok, %{"steps" => [step]}} = Loom.Client.get(c.app, id)
    assert hd(step["attempts"])["budget"]["usage_microunits"] == 14
    assert hd(step["attempts"])["budget"]["status"] == "overrun"
  end

  @tag accounting: true
  test "concurrent call reservations share one attempt allowance and revoked capture stays denied",
       c do
    id = submit(c, "remote", "racing-calls")
    identity = manual(c, id)
    {:ok, _} = W.start(c.worker, identity)

    results =
      1..8
      |> Task.async_stream(
        fn n ->
          body =
            Map.merge(identity, %{
              "call_id" => "race-#{n}",
              "max_microunits" => 6,
              "max_tokens" => 6
            })

          {body, W.reserve_usage(c.worker, body)}
        end,
        max_concurrency: 8
      )
      |> Enum.map(fn {:ok, r} -> r end)

    winners = for {body, {:ok, _}} <- results, do: body
    assert length(winners) == 1

    report =
      Map.merge(identity, %{
        "call_id" => hd(winners)["call_id"],
        "microunits" => 4,
        "tokens" => 4,
        "receipt_ref" => "fixture-race"
      })

    :ets.insert(c.table, {{"worker", :capture_usage}, true})
    assert {:error, %{status: 403}} = W.capture_usage(c.worker, report)
    :ets.delete(c.table, {"worker", :capture_usage})
    assert {:ok, _} = W.capture_usage(c.worker, report)
  end

  @tag :postgres
  @tag accounting: true
  test "call reservations survive restart, retain exact identity and accept one late receipt",
       c do
    id = submit(c, "remote", "restart-call")
    identity = manual(c, id)
    {:ok, _} = W.start(c.worker, identity)

    reservation =
      Map.merge(identity, %{
        "call_id" => "persistent-call",
        "max_microunits" => 10,
        "max_tokens" => 10
      })

    {:ok, receipt} = W.reserve_usage(c.worker, reservation)
    stop_supervised!({Loom.Instance, c.options[:id]})
    start_supervised!({Loom, c.options})
    assert {:ok, ^receipt} = W.reserve_usage(c.worker, reservation)

    report =
      Map.merge(identity, %{
        "call_id" => "persistent-call",
        "microunits" => 8,
        "tokens" => 8,
        "receipt_ref" => "persistent-receipt"
      })

    {:ok, settled} = W.capture_usage(c.worker, report)
    assert {:ok, ^settled} = W.capture_usage(c.worker, report)

    {:ok, _} =
      W.complete(
        c.worker,
        Map.merge(identity, %{
          "outcome" => "completed",
          "output" => %{},
          "receipt_ref" => "completed"
        })
      )

    await(id, :completed)
    {:ok, %{"steps" => [step]}} = Loom.Client.get(c.app, id)
    assert hd(step["attempts"])["budget"]["usage_microunits"] == 8
  end

  @tag tracing: true
  test "real OpenTelemetry connects submission, dispatch, worker and downstream without changing replay",
       c do
    Application.put_env(:opentelemetry, :processors, [
      {:otel_batch_processor,
       %{
         exporter: {:otel_exporter_pid, self()},
         scheduled_delay_ms: 10,
         max_queue_size: 64,
         exporting_timeout_ms: 1000
       }}
    ])

    {:ok, _} = Application.ensure_all_started(:opentelemetry)

    on_exit(fn ->
      Application.stop(:opentelemetry)
      Application.delete_env(:opentelemetry, :processors)
    end)

    parent = "00-11111111111111111111111111111111-2222222222222222-01"
    client = Map.put(c.app, :tracing, true)

    id =
      :loom_trace.span(true, parent, "fixture.request", :parent, fn ->
        submit(%{c | app: client}, "remote", "traced")
      end)

    # A new request span must preserve the original durable submission identity.
    assert ^id =
             :loom_trace.span(true, :undefined, "fixture.replay", :parent, fn ->
               submit(%{c | app: client}, "remote", "traced")
             end)

    start_runtime(c)
    await(id, :completed)
    assert_receive {:worker_trace, dispatch_parent, worker_parent, downstream}, 3000

    for p <- [dispatch_parent, worker_parent, downstream] do
      assert String.starts_with?(p, "00-11111111111111111111111111111111-")
    end

    refute dispatch_parent == worker_parent
    refute worker_parent == downstream
    spans = collect_spans([], 100)
    names = Enum.map(spans, &span(&1, :name))

    for name <- [
          "loom.http",
          "loom.submission",
          "loom.dispatch",
          "loom.worker.execute",
          "fixture.downstream"
        ] do
      assert name in names
    end

    worker = Enum.find(spans, &(span(&1, :name) == "loom.worker.execute"))
    child = Enum.find(spans, &(span(&1, :name) == "fixture.downstream"))
    assert span(child, :parent_span_id) == span(worker, :span_id)
    assert :loom_trace.capture() == :undefined
    assert {:ok, %{"workers" => [_]}} = W.inventory(c.app)
  end

  defp collect_spans(acc, timeout) do
    receive do
      {:span, value} -> collect_spans([value | acc], timeout)
    after
      timeout -> acc
    end
  end

  test "presence is scoped, replay does not renew, stale sessions can be replaced", c do
    command = %{
      "session_id" => "boot-1",
      "sequence" => 1,
      "active" => 0,
      "max_concurrency" => 2,
      "operations" => filters()["operations"]
    }

    assert {:ok, receipt} = W.presence(c.worker, command)
    assert {:ok, ^receipt} = W.presence(c.worker, command)
    assert {:ok, %{"workers" => [row]}} = W.inventory(c.app)
    assert row["freshness"] == "fresh"
    assert row["active"] == 0
    assert {:error, %{status: 403}} = W.presence(c.app, command)
    assert {:error, %{status: 403}} = W.inventory(c.worker)
    assert {:error, _} = W.presence(c.worker, %{command | "session_id" => "boot-2"})
    assert {:error, _} = W.presence(c.worker, %{command | "active" => 1})
    assert {:ok, _} = W.presence(c.worker, %{command | "sequence" => 2, "active" => 1})
    assert {:error, _} = W.presence(c.worker, command)

    presence = :loom_instance.service(__MODULE__.Instance, :loom_worker_presence)

    :sys.replace_state(presence, fn rows ->
      Map.new(rows, fn {key, value} -> {key, %{value | seen: value.seen - 30_001}} end)
    end)

    assert {:ok, %{"workers" => [stale]}} = W.inventory(c.app)
    assert stale["freshness"] == "stale"
    assert stale["active"] == nil
    assert {:ok, _} = W.presence(c.worker, %{command | "session_id" => "boot-2"})
    assert {:error, _} = W.presence(c.worker, %{command | "sequence" => 3})

    :ets.insert(c.table, {{context("app").actor.id, :observe_worker}, true})
    assert {:ok, %{"workers" => []}} = W.inventory(c.app)
    :ets.insert(c.table, {{context("worker").actor.id, :worker_presence}, true})
    assert {:error, %{status: 403}} = W.presence(c.worker, command)
  end

  test "presence is isolated by credential scope and retention is bounded", c do
    command = %{
      "session_id" => "boot",
      "sequence" => 1,
      "active" => 0,
      "max_concurrency" => 1,
      "operations" => filters()["operations"]
    }

    assert {:ok, _} = W.presence(%{c.worker | token: "other"}, command)
    assert {:ok, %{"workers" => []}} = W.inventory(c.app)
    presence = :loom_instance.service(__MODULE__.Instance, :loom_worker_presence)

    :sys.replace_state(presence, fn rows ->
      Map.new(rows, fn {key, value} -> {key, %{value | seen: value.seen - 60_001}} end)
    end)

    assert {:ok, %{"workers" => []}} = W.inventory(c.app)
    assert :sys.get_state(presence) == %{}

    assert {:error, %{status: 422}} = W.presence(c.worker, %{command | "active" => 2})
    assert {:error, %{status: 422}} = W.presence(c.worker, Map.put(command, "scope", %{}))
  end

  test "presence enforces instance and scope bounds under concurrent announcements", c do
    command = %{
      session_id: "boot",
      sequence: 1,
      active: 0,
      max_concurrency: 1,
      operations: [%{operation: "fixture.draft", version: "1"}]
    }

    publish = fn scope, n ->
      context = %{
        context("worker")
        | scope: %{application: scope, tenant: "test", resource: "runs"},
          actor: %{id: "worker-#{n}", authority_ref: "fixture"}
      }

      Loom.Workers.presence(__MODULE__.Instance, context, command)
    end

    results =
      1..65
      |> Task.async_stream(&publish.("app", &1), max_concurrency: 8)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 64
    assert {:ok, %{"workers" => rows}} = W.inventory(c.app)
    assert length(rows) == 64

    for scope <- 1..15, worker <- 1..64 do
      assert {:ok, _} = publish.("scope-#{scope}", worker)
    end

    assert {:error, %{code: :presence_limit_reached}} = publish.("overflow", 1)
    presence = :loom_instance.service(__MODULE__.Instance, :loom_worker_presence)
    assert map_size(:sys.get_state(presence)) == 1024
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

  test "cancellation marks remote cleanup atomically even when the scheduler is paused", c do
    id = submit(c, "remote", "cancel-handoff")
    identity = manual(c, id)
    {:ok, _} = W.start(c.worker, identity)
    manager = :loom_instance.service(__MODULE__.Instance, :loom_project_sup_sup)
    {:ok, supervisor} = :loom_project_sup_sup.project_pid(manager, id)

    {:loom_scheduler, scheduler, _, _} =
      List.keyfind(:supervisor.which_children(supervisor), :loom_scheduler, 0)

    :ok = :sys.suspend(scheduler)

    try do
      {:ok, snapshot} = Loom.Client.get(c.app, id)

      {:ok, _} =
        Loom.Client.cancel(c.app, id, %{
          "command_id" => "cancel",
          "expected_revision" => snapshot["revision"],
          "reason" => "paused scheduler"
        })

      assert {:ok, %{"cancel_requested" => true}} = W.status(c.worker, identity)
      Process.sleep(200)

      assert {:ok, %{"requires_reconciliation" => false}} =
               W.complete(
                 c.worker,
                 Map.merge(identity, %{
                   "outcome" => "cancelled",
                   "output" => %{},
                   "receipt_ref" => "cleaned"
                 })
               )
    after
      :sys.resume(scheduler)
    end

    await(id, :cancelled)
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
  test "host can disable previously opted-in reattachment and automatic recovery", c do
    id = submit(c, "remote", "disabled-reattach")
    manual(c, id)
    stop_supervised!({Loom.Instance, c.options[:id]})
    remote = %{c.options[:remote] | recovery: :explicit}

    start_supervised!(
      {Loom,
       c.options |> Keyword.put(:remote, remote) |> Keyword.put(:restart_recovery, :explicit)}
    )

    await(id, :suspended)
    refute_reattached(c, id)
  end

  @tag :postgres
  test "without reattachment, automatic restart recovery watches a live attempt again", c do
    id = submit(c, "remote", "automatic-restart")
    command = manual(c, id)
    {:ok, _} = W.start(c.worker, command)
    stop_supervised!({Loom.Instance, c.options[:id]})
    remote = %{c.options[:remote] | recovery: :explicit}
    start_supervised!({Loom, Keyword.put(c.options, :remote, remote)})

    result =
      Map.merge(command, %{"outcome" => "completed", "output" => %{}, "receipt_ref" => "fixture"})

    assert {:ok, %{"requires_reconciliation" => false}} = W.complete(c.worker, result)
    await(id, :completed)
    refute_reattached(c, id)
    assert {:ok, %{"events" => events}} = Loom.Client.events(c.app, id)
    assert Enum.any?(events, &(&1["type"] == "workflow_recovered"))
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
         tracing: c.tracing,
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
