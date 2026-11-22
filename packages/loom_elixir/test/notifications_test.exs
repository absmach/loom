defmodule LoomNotificationsTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(:gate_decision, _, %{command: %{receipt_ref: "receipt"}}, _), do: :allow
    def authorize(:gate_decision, _, _, _), do: :deny
    def authorize(_, %{actor: %{authority_ref: "grant"}}, _, _), do: :allow
    def authorize(_, _, _, _), do: :deny
  end

  defmodule Operation do
    @behaviour Loom.Operation
    def execute(envelope, _) do
      case envelope.input["workflow"]["mode"] do
        "fail" -> Loom.Operation.result(envelope, :failed, %{"secret" => "do-not-leak"})
        "uncertain" -> Loom.Operation.result(envelope, :uncertain, %{})
        _ -> Loom.Operation.result(envelope, :completed, %{"secret" => "do-not-leak"})
      end
    end
  end

  # Records each call; an ETS counter makes the first `fail_first` calls fail.
  defmodule Recorder do
    @behaviour Loom.Notifier
    def notify(package, %{owner: owner, table: table, fail_first: n} = options) do
      calls = :ets.update_counter(table, :calls, 1, {:calls, 0})
      send(owner, {:notified, package})

      cond do
        Map.get(options, :hang) -> Process.sleep(:infinity)
        calls <= n -> {:error, :receiver_down}
        true -> {:ok, %{receipt_ref: "rcpt-#{calls}"}}
      end
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "notify"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  defp start(name, notification, extra \\ []) do
    table = :ets.new(:notify_calls, [:public])
    entry = %{module: Operation, options: %{}, effect: :read_only}

    notification =
      Map.merge(
        %{adapter: Recorder, adapter_options: %{owner: self(), table: table, fail_first: 0}},
        notification,
        fn
          :adapter_options, base, more -> Map.merge(base, more)
          _, _, more -> more
        end
      )

    start_supervised!(
      {Loom,
       [
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry},
         notification: notification
       ] ++ extra},
      id: name
    )
  end

  defp submit(i, id, mode) do
    command = Loom.Workflow.submission(Loom.Testing.fixture(), id, id, %{"mode" => mode})
    {:ok, %{workflow_id: run}} = Loom.submit(i, @context, command)
    run
  end

  test "approval, completion and failure notifications carry identity but no payloads" do
    i = start(:lifecycle, %{types: [:approval_needed, :run_completed, :run_failed]})
    run = submit(i, "approve-me", "ok")

    assert_receive {:notified, %{type: :approval_needed, step_id: "accept"} = approval}, 2_000
    assert approval.workflow_id == run and approval.host_run_id == "approve-me"
    assert approval.scope == @context.scope and approval.attempt == 1
    assert approval.actor_id == "user"
    refute inspect(approval) =~ "do-not-leak"

    {:ok, waiting} = Loom.Testing.await_status(i, @context, run, :waiting_for_approval)
    {:ok, decision} = Loom.Workflow.decision(waiting, "accept", "decide", :approve, "receipt")
    {:ok, _} = Loom.decide_gate(i, @context, decision)
    assert_receive {:notified, %{type: :run_completed, workflow_id: ^run, step_id: :null}}, 2_000

    failed = submit(i, "fails", "fail")
    assert_receive {:notified, %{type: :run_failed, workflow_id: ^failed} = failure}, 2_000
    assert failure.workflow_status == :failed
    refute inspect(failure) =~ "do-not-leak"
    refute_receive {:notified, %{type: :run_suspended}}, 100
    assert %{delivered: 3, failed: 0} = Loom.Notifier.status(i)
  end

  test "unconfigured types are not recorded" do
    i = start(:filtered, %{types: [:run_completed]})
    _ = submit(i, "suspends", "uncertain")
    refute_receive {:notified, _}, 300
  end

  test "failed deliveries back off and retry, then succeed with the same notification id" do
    i =
      start(:retry, %{types: [:run_failed], retry_delay_ms: 20, adapter_options: %{fail_first: 2}})

    run = submit(i, "retried", "fail")

    assert_receive {:notified, %{notification_id: id, attempt: 1, workflow_id: ^run}}, 2_000
    assert_receive {:notified, %{notification_id: ^id, attempt: 2}}, 2_000
    assert_receive {:notified, %{notification_id: ^id, attempt: 3}}, 2_000
    refute_receive {:notified, _}, 200
    assert %{delivered: 1, retried: 2, failed: 0} = Loom.Notifier.status(i)
  end

  test "delivery stops after max attempts and keeps the record as failed" do
    i =
      start(:give_up, %{
        types: [:run_failed],
        max_attempts: 2,
        retry_delay_ms: 10,
        adapter_options: %{fail_first: 100}
      })

    _ = submit(i, "unreachable", "fail")
    assert_receive {:notified, %{attempt: 1}}, 2_000
    assert_receive {:notified, %{attempt: 2}}, 2_000
    refute_receive {:notified, _}, 300
    assert %{delivered: 0, retried: 1, failed: 1} = Loom.Notifier.status(i)
    assert Loom.Notifier.deliver_due(i) == 0
  end

  test "a hanging adapter is bounded by its timeout and retried" do
    i =
      start(:hang, %{
        types: [:run_failed],
        timeout_ms: 50,
        retry_delay_ms: 10,
        max_attempts: 2,
        adapter_options: %{hang: true}
      })

    _ = submit(i, "hangs", "fail")
    assert_receive {:notified, %{attempt: 1}}, 2_000
    assert_receive {:notified, %{attempt: 2}}, 2_000
    assert %{failed: 1} = Loom.Notifier.status(i)
  end

  test "budget-blocked admissions notify" do
    i =
      start(:budget, %{types: [:budget_blocked, :run_failed]}, budget_microunits: 10)

    _ = Loom.Notifier.status(i)
    # The fixture's operations reserve nothing, so the instance budget denies them.
    run = submit(i, "no-budget", "ok")
    assert_receive {:notified, %{type: :budget_blocked, workflow_id: ^run}}, 2_000
    assert_receive {:notified, %{type: :run_failed, workflow_id: ^run}}, 2_000
  end

  test "unknown notification types or bounds are rejected at start" do
    for bad <- [%{types: [:run_exploded]}, %{types: [:run_failed], max_attempts: 0}] do
      assert {:error, _} =
               start_supervised(
                 {Loom,
                  id: Loom.PostgresTestStorage.id(),
                  storage: Loom.PostgresTestStorage.storage(),
                  notification: bad},
                 id: {:bad, bad}
               )
    end
  end
end
