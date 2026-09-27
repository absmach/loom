defmodule Loom.Dashboard.ActionsTest do
  use ExUnit.Case, async: true
  alias Loom.Dashboard.Actions

  defmodule ReadOnlyHost do
    def resolve(_), do: {:error, :forbidden}
  end

  defmodule BrokenReceiptHost do
    def authorize_action(_, _, _), do: raise("receipt service failed")
  end

  defmodule UnexpectedReceiptHost do
    def authorize_action(_, _, _), do: :allow
  end

  defmodule UsageHost do
    def actions(_, _), do: [:reconcile, :cancel_effect]
    def authorize_action(_, _, _), do: :ok
  end

  defmodule RetryHost do
    def actions(_, _), do: [:retry]
    def authorize_action(_, _, _), do: :ok
  end

  test "retry requires the exact eligible attempt and tolerates evidence loading" do
    Code.ensure_loaded!(RetryHost)

    run = %{
      status: :suspended,
      continuation: %{retry: %{eligible: true, step_id: "draft", attempt_id: "one"}}
    }

    step = %{id: "draft", status: :uncertain}
    assert Actions.available(RetryHost, %{}, run, step, nil) == []
    assert Actions.available(RetryHost, %{}, run, nil, %{attempt_id: "one"}) == []
    assert Actions.available(RetryHost, %{}, run, step, %{attempt_id: "old"}) == []
    assert Actions.available(RetryHost, %{}, run, step, %{attempt_id: "one"}) == [:retry]
    blocked = put_in(run, [:continuation, :retry, :eligible], false)
    assert Actions.available(RetryHost, %{}, blocked, step, %{attempt_id: "one"}) == []
  end

  defmodule ScheduleHost do
    def actions(_, _), do: [:schedule_retry, :cancel_retry]
    def authorize_action(_, _, _), do: :ok
  end

  test "schedule actions require host opt-in, exact evidence and a pending schedule" do
    Code.ensure_loaded!(ScheduleHost)

    run = %{
      status: :suspended,
      continuation: %{
        retry: %{eligible: true, step_id: "draft", attempt_id: "one"},
        retry_schedule: %{status: :not_scheduled}
      }
    }

    step = %{id: "draft", status: :uncertain}
    assert Actions.available(ScheduleHost, %{}, run, step, nil) == []
    assert Actions.available(ScheduleHost, %{}, run, step, %{attempt_id: "old"}) == []

    assert Actions.available(ScheduleHost, %{}, run, step, %{attempt_id: "one"}) == [
             :schedule_retry
           ]

    pending =
      run
      |> put_in([:continuation, :retry, :eligible], false)
      |> put_in([:continuation, :retry_schedule, :status], :scheduled)

    assert Actions.available(ScheduleHost, %{}, pending, step, nil) == [:cancel_retry]
    cancelled = put_in(pending, [:continuation, :retry_schedule, :status], :cancelled)
    assert Actions.available(ScheduleHost, %{}, cancelled, step, nil) == []
  end

  test "terminal usage recovery requires a host action and remains bounded" do
    Code.ensure_loaded!(UsageHost)
    Code.ensure_loaded!(ReadOnlyHost)

    evidence = %{
      status: :completed,
      budget: %{usage_check_available: true},
      reconciliation: %{supported: true, status: :not_checked, checks: 0, limit: 32}
    }

    assert Actions.available(
             UsageHost,
             %{},
             %{status: :completed},
             %{status: :completed},
             evidence
           ) == [:reconcile]

    assert Actions.available(
             ReadOnlyHost,
             %{},
             %{status: :completed},
             %{status: :completed},
             evidence
           ) == []

    busy = put_in(evidence, [:reconciliation, :status], :checking)

    assert Actions.available(UsageHost, %{}, %{status: :completed}, %{status: :completed}, busy) ==
             []

    exhausted = put_in(evidence, [:reconciliation, :checks], 32)

    assert Actions.available(
             UsageHost,
             %{},
             %{status: :completed},
             %{status: :completed},
             exhausted
           ) == []
  end

  defmodule HoldHost do
    def actions(_, _), do: [:cancel, :resume]
    def authorize_action(_, _, _), do: :ok
  end

  test "only safely cancellable admission holds offer suspended cancellation" do
    Code.ensure_loaded!(HoldHost)

    run = %{
      status: :suspended,
      continuation: %{eligible: false},
      admission_hold: %{cancellable: true}
    }

    step = %{id: "draft", status: :failed}
    assert Actions.available(HoldHost, %{}, run, step) == [:cancel]
    assert Actions.available(ReadOnlyHost, %{}, run, step) == []

    assert Actions.available(HoldHost, %{}, put_in(run.admission_hold.cancellable, false), step) ==
             []

    assert Actions.available(HoldHost, %{}, put_in(run.continuation.eligible, true), step) == [
             :cancel,
             :resume
           ]
  end

  test "existing read-only resolvers do not implicitly gain operator actions" do
    Code.ensure_loaded!(ReadOnlyHost)

    assert Actions.available(ReadOnlyHost, %{}, %{status: :waiting_for_approval}, %{
             status: :waiting_gate
           }) == []
  end

  test "receipt errors and non-receipt approvals fail closed" do
    pending = %{action: :approve, prepared: nil, command: %{command_id: "decision"}}
    assert {:error, %{code: :forbidden}} = Actions.prepare(BrokenReceiptHost, %{}, pending, nil)

    assert {:error, %{code: :forbidden}} =
             Actions.prepare(UnexpectedReceiptHost, %{}, pending, nil)
  end

  test "a lost-ack retry retains the exact prepared command, reason and receipt" do
    command = %{command_id: "decision", reason: "original", receipt_ref: "original-receipt"}
    pending = %{prepared: command}
    # The receipt issuer must not issue a different command on network uncertainty.
    assert {:ok, ^command} = Actions.prepare(BrokenReceiptHost, %{}, pending, "edited reason")
  end
end
