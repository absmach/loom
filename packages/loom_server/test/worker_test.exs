# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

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

  setup tags do
    table = :ets.new(:worker_policy, [:public])

    entry = %{
      module: NeverExecute,
      options: %{},
      effect: :idempotent_mutation,
      dispatch: :remote,
      reserve_microunits: 100
    }

    options = [
      id: "worker-#{System.unique_integer([:positive])}",
      name: __MODULE__.Instance,
      storage: Loom.ServerTestStorage.storage(),
      budget_microunits: 1000,
      remote: %{cancel_grace_ms: tags[:cancel_grace_ms] || 0},
      authorization: %{module: Policy, options: %{table: table}},
      operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}
    ]

    start_supervised!({Loom, options})
    fixture = Loom.Testing.fixture()
    fixture = %{fixture | limits: %{fixture.limits | max_cost_microunits: 1000}}

    server =
      start_supervised!(
        {Loom.Server,
         [
           instance: __MODULE__.Instance,
           workflows: %{{"draft-review", "1"} => fixture},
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

    assert length(methods) == 21

    assert {:error, %{status: 404}} =
             W.pending(%{c.worker | token: "other-scope"}, %{"workflow_id" => c.id})

    first = claim(c)
    assert {:ok, receipt} = W.claim(c.worker, first)
    assert receipt["envelope"]["generation"] == 1
    assert {:ok, ^receipt} = W.claim(c.worker, first)
    assert {:error, %{status: 409}} = W.claim(c.worker, %{first | "claim_id" => "different"})
    assert {:error, %{status: 409}} = W.start(%{c.worker | token: "other-worker"}, first)
    # A completion before `start` is refused: the worker had no permission to run.
    assert {:error, %{status: 409, response: %{"error" => %{"code" => "attempt_not_started"}}}} =
             W.complete(c.worker, completion(first))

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

  test "late usage fills only a missing field and keeps both completion receipts replayable", c do
    identity = claim(c)
    {:ok, _} = W.start(c.worker, identity)
    initial = completion(identity)
    {:ok, original_reply} = W.complete(c.worker, initial)

    eventually(fn ->
      case Loom.Client.attempt(c.app, c.id, "draft", identity["attempt_id"]) do
        {:ok, %{"status" => "completed", "budget" => %{"status" => "reserved"}}} -> true
        _ -> false
      end
    end)

    enriched = Map.put(initial, "usage_microunits", 3)
    assert {:ok, %{"requires_reconciliation" => true} = reply} = W.complete(c.worker, enriched)
    assert {:ok, ^reply} = W.complete(c.worker, enriched)
    assert {:ok, ^original_reply} = W.complete(c.worker, initial)

    assert {:error, %{status: 409}} =
             W.complete(c.worker, Map.put(enriched, "usage_microunits", 4))

    assert {:error, %{status: 409}} = W.complete(c.worker, Map.put(enriched, "output", nil))

    # The next step keeps advancing the run's revision, so a revision read just
    # before the command can be stale by the time it lands. Retry on a fresh one;
    # a rejected stale command records no receipt, so its ID can be reused.
    eventually(fn ->
      {:ok, run} = Loom.Client.get(c.app, c.id)

      case Loom.Client.reconcile(c.app, c.id, %{
             "command_id" => "late-usage",
             "expected_revision" => run["revision"],
             "step_id" => "draft",
             "attempt_id" => identity["attempt_id"]
           }) do
        {:ok, _} -> true
        {:error, %{status: 409, response: %{"error" => %{"code" => "stale_revision"}}}} -> false
      end
    end)

    eventually(fn ->
      case Loom.Client.attempt(c.app, c.id, "draft", identity["attempt_id"]) do
        {:ok, %{"budget" => %{"status" => "settled", "usage_microunits" => 3}}} -> true
        _ -> false
      end
    end)

    :ets.insert(c.table, {{"worker", :worker_complete}, true})
    assert {:error, %{status: 403}} = W.complete(c.worker, enriched)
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

  test "cancellation before claim proves no execution and closes the workflow", c do
    attempt =
      eventually(fn ->
        case W.pending(c.worker, %{"workflow_id" => c.id}) do
          {:ok, %{"attempts" => [a | _]}} -> a
          _ -> false
        end
      end)

    cancel(c, "unclaimed")

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), c.id, :cancelled)

    identity = %{
      "workflow_id" => c.id,
      "attempt_id" => attempt["attempt_id"],
      "claim_id" => "late"
    }

    assert {:error, %{status: 409}} = W.claim(c.worker, identity)
    assert {:ok, %{"attempts" => []}} = W.pending(c.worker, %{"workflow_id" => c.id})

    assert {:ok, %{"budget" => %{"status" => "settled", "usage_microunits" => 0}}} =
             Loom.Client.attempt(c.app, c.id, "draft", attempt["attempt_id"])
  end

  test "cancellation after claim fences a delayed start", c do
    identity = claim(c)
    cancel(c, "claimed")

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), c.id, :cancelled)

    assert {:error, %{status: 409}} = W.start(c.worker, identity)
    assert {:error, %{status: 409}} = W.complete(c.worker, completion(identity))

    # A service-owned no-start proof is not a worker completion receipt, even
    # when a delayed worker submits exactly the same result.
    no_start =
      Map.merge(identity, %{
        "outcome" => "cancelled",
        "output" => nil,
        "receipt_ref" => "loom:not-started:" <> identity["attempt_id"],
        "usage_microunits" => 0
      })

    assert {:error, %{status: 409}} = W.complete(c.worker, no_start)
    assert {:ok, %{"cancel_requested" => true}} = W.status(c.worker, identity)
  end

  test "suspended cancellation requires stopped runtime evidence before explicit retirement", c do
    identity = claim(c)
    assert {:ok, _} = W.start(c.worker, identity)
    runtime = Map.put(identity, "session_id", "runtime")
    assert {:ok, _} = W.runtime_prepare(c.worker, runtime)
    assert {:ok, _} = W.runtime_bound(c.worker, runtime)
    cancel(c, "running")

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), c.id, :suspended)

    assert {:ok, receipt} = W.complete(c.worker, completion(identity))
    assert receipt["requires_reconciliation"]
    {:ok, snapshot} = Loom.Client.get(c.app, c.id)

    assert {:error, %{status: 422}} =
             Loom.Client.cancel(c.app, c.id, %{
               "command_id" => "too-early",
               "expected_revision" => snapshot["revision"],
               "reason" => "still uncertain"
             })

    check = %{
      "command_id" => "before-stop",
      "expected_revision" => snapshot["revision"],
      "step_id" => "draft",
      "attempt_id" => identity["attempt_id"]
    }

    assert {:ok, _} = Loom.Client.reconcile(c.app, c.id, check)

    eventually(fn ->
      {:ok, a} = Loom.Client.attempt(c.app, c.id, "draft", identity["attempt_id"])
      a["reconciliation"]["status"] == "checked" and a["status"] == "uncertain"
    end)

    stopped = Map.put(runtime, "receipt_ref", "stopped-runtime")
    assert {:ok, stop_receipt} = W.runtime_stopped(c.worker, stopped)
    assert {:ok, ^stop_receipt} = W.runtime_stopped(c.worker, stopped)
    assert {:ok, ^receipt} = W.complete(c.worker, completion(identity))
    reconcile(c, identity)
    command = cancel(c, "retire")

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), c.id, :cancelled)

    assert {:ok, _} = Loom.Client.cancel(c.app, c.id, command)
    assert {:ok, %{"attempts" => []}} = W.pending(c.worker, %{"workflow_id" => c.id})
    assert {:ok, ^receipt} = W.complete(c.worker, completion(identity))
    assert {:ok, %{"status" => "cancelled"}} = Loom.Client.get(c.app, c.id)
  end

  @tag cancel_grace_ms: 8000
  test "cooperative cancellation waits for prepared runtime cleanup before settling", c do
    identity = claim(c)
    assert {:ok, _} = W.start(c.worker, identity)
    runtime = Map.put(identity, "session_id", "prepared-runtime")
    assert {:ok, _} = W.runtime_prepare(c.worker, runtime)
    cancel(c, "prepared-during-grace")
    assert {:ok, receipt} = W.complete(c.worker, completion(identity))

    assert {:error, %{code: :await_timeout, last_status: :cancelling}} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), c.id, :cancelled,
               timeout: 250
             )

    assert {:ok, %{"status" => "running"}} =
             Loom.Client.attempt(c.app, c.id, "draft", identity["attempt_id"])

    assert {:ok, _} =
             W.runtime_stopped(c.worker, Map.put(runtime, "receipt_ref", "prepared-stopped"))

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), c.id, :cancelled)

    assert {:ok, ^receipt} = W.complete(c.worker, completion(identity))

    assert {:ok, %{"status" => "completed"}} =
             Loom.Client.attempt(c.app, c.id, "draft", identity["attempt_id"])
  end

  @tag cancel_grace_ms: 1000
  test "cooperative cancellation suspends when runtime cleanup outlasts the grace period", c do
    identity = claim(c)
    assert {:ok, _} = W.start(c.worker, identity)
    runtime = Map.put(identity, "session_id", "running-runtime")
    assert {:ok, _} = W.runtime_prepare(c.worker, runtime)
    assert {:ok, _} = W.runtime_bound(c.worker, runtime)
    cancel(c, "running-during-grace")
    assert {:ok, receipt} = W.complete(c.worker, completion(identity))

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), c.id, :suspended)

    assert {:ok, %{"status" => "uncertain"}} =
             Loom.Client.attempt(c.app, c.id, "draft", identity["attempt_id"])

    assert {:ok, _} =
             W.runtime_stopped(c.worker, Map.put(runtime, "receipt_ref", "running-stopped"))

    reconcile(c, identity)
    cancel(c, "retire-after-grace")

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), c.id, :cancelled)

    assert {:ok, ^receipt} = W.complete(c.worker, completion(identity))
  end

  defp cancel(c, id) do
    {:ok, snapshot} = Loom.Client.get(c.app, c.id)

    command = %{
      "command_id" => id,
      "expected_revision" => snapshot["revision"],
      "reason" => "test"
    }

    assert {:ok, _} = Loom.Client.cancel(c.app, c.id, command)
    command
  end

  @tag :postgres
  test "service restart retains cancelled work and late usage until exact receipts settle", c do
    identity = claim(c)
    assert {:ok, _} = W.start(c.worker, identity)
    runtime = Map.put(identity, "session_id", "restart-runtime")
    assert {:ok, _} = W.runtime_prepare(c.worker, runtime)
    assert {:ok, _} = W.runtime_bound(c.worker, runtime)

    call =
      Map.merge(identity, %{
        "call_id" => "cancelled-call",
        "max_microunits" => 10,
        "max_tokens" => 20
      })

    assert {:ok, _} = W.reserve_usage(c.worker, call)
    cancel(c, "before-restart")

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), c.id, :suspended)

    stop_supervised!({Loom.Instance, c.options[:id]})
    start_supervised!({Loom, c.options})
    assert {:ok, %{"cancel_requested" => true}} = W.status(c.worker, identity)
    stopped = Map.put(runtime, "receipt_ref", "restart-stopped")
    assert {:ok, stopped_reply} = W.runtime_stopped(c.worker, stopped)
    result = completion(identity) |> Map.put("usage_microunits", 0)
    assert {:ok, completion_reply} = W.complete(c.worker, result)
    assert completion_reply["requires_reconciliation"]
    reconcile(c, identity)
    cancel(c, "after-restart")

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), c.id, :cancelled)

    # Aggregate zero never discards a reserved provider call.
    assert {:ok, %{"budget" => %{"status" => "reserved"}}} =
             Loom.Client.attempt(c.app, c.id, "draft", identity["attempt_id"])

    usage =
      Map.merge(identity, %{
        "call_id" => "cancelled-call",
        "microunits" => 3,
        "tokens" => 4,
        "receipt_ref" => "provider-final"
      })

    assert {:ok, usage_reply} = W.capture_usage(c.worker, usage)
    stop_supervised!({Loom.Instance, c.options[:id]})
    start_supervised!({Loom, c.options})
    assert {:ok, ^usage_reply} = W.capture_usage(c.worker, usage)
    assert {:ok, ^stopped_reply} = W.runtime_stopped(c.worker, stopped)
    assert {:ok, ^completion_reply} = W.complete(c.worker, result)
    assert {:error, %{status: 409}} = W.capture_usage(c.worker, %{usage | "microunits" => 4})

    assert {:ok, %{"budget" => %{"status" => "settled", "usage_microunits" => 3}}} =
             Loom.Client.attempt(c.app, c.id, "draft", identity["attempt_id"])

    assert {:ok, %{"status" => "cancelled"}} = Loom.Client.get(c.app, c.id)
    assert {:ok, %{"attempts" => []}} = W.pending(c.worker, %{"workflow_id" => c.id})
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
  test "explicit restart recovery retains claims and completions without redispatch", c do
    explicit = Keyword.put(c.options, :restart_recovery, :explicit)
    command = claim(c)
    assert {:ok, started} = W.start(c.worker, command)
    stop_supervised!({Loom.Instance, c.options[:id]})
    start_supervised!({Loom, explicit})

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), c.id, :suspended)

    assert {:ok, ^started} = W.start(c.worker, command)
    assert {:ok, receipt} = W.complete(c.worker, completion(command))
    assert receipt["requires_reconciliation"]
    stop_supervised!({Loom.Instance, c.options[:id]})
    start_supervised!({Loom, explicit})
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
