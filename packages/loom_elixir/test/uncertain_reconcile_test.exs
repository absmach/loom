# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomUncertainReconcileTest do
  # The ways out of a run suspended on an uncertain attempt: the operator
  # inspects it, then retries (only on safely_retryable evidence), or ends the
  # run. Cancel is refused while the effect is unknown and accepted once
  # inspection has settled it.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # Fails on its first execution and completes after. Inspection reports a
  # finished attempt as it ended, and an unfinished one as safe to retry.
  defmodule Flaky do
    @behaviour Loom.Operation
    def execute(envelope, %{ledger: ledger} = options) do
      Process.sleep(Map.get(options, :delay, 0))
      runs = :ets.update_counter(ledger, :runs, 1, {:runs, 0})
      outcome = if runs == 1, do: :failed, else: :completed
      :ets.insert(ledger, {envelope.attempt_id, outcome})
      report(envelope, outcome)
    end

    def inspect(envelope, %{ledger: ledger, inspect: answer}) do
      case answer do
        :as_executed -> report(envelope, :ets.lookup_element(ledger, envelope.attempt_id, 2))
        :safely_retryable -> report(envelope, :safely_retryable)
      end
    end

    defp report(envelope, :completed),
      do: Loom.Operation.result(envelope, :completed, %{"ok" => true}, receipt_ref: "r")

    defp report(envelope, outcome),
      do: Loom.Operation.result(envelope, outcome, %{"reason" => "flaky"}, receipt_ref: "r")
  end

  # Safe to repeat whenever inspected; reports its cost once the provider knows it.
  defmodule Metered do
    @behaviour Loom.Operation
    def execute(envelope, _), do: Loom.Operation.result(envelope, :uncertain, %{})

    def inspect(envelope, %{ledger: ledger}) do
      cost = for {:cost, n} <- :ets.lookup(ledger, :cost), do: {:usage_microunits, n}
      Loom.Operation.result(envelope, :safely_retryable, %{}, [receipt_ref: "m"] ++ cost)
    end
  end

  # Fails for good: a step the run cannot get past. It fails after the steps
  # started beside it are running, as a run that fails no sooner than that.
  defmodule Decline do
    @behaviour Loom.Operation
    def execute(envelope, _) do
      Process.sleep(100)

      Loom.Operation.result(envelope, :failed, %{"reason" => "declined"},
        retryable: false,
        receipt_ref: "r"
      )
    end
  end

  # A read without inspect/2: repeating it is safe by its declared effect.
  defmodule Read do
    @behaviour Loom.Operation
    def execute(envelope, _), do: Loom.Operation.result(envelope, :completed, %{"read" => true})
  end

  # A journaled step making one call once the test lets it go.
  defmodule Note do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      send(owner, {:note, self()})
      receive do: (:go -> :ok)
      {:ok, _} = Loom.Journal.step(options, "call", :idempotent_mutation, fn -> {:ok, %{}} end)
      Loom.Operation.result(envelope, :completed, %{}, receipt_ref: "r")
    end
  end

  # A Note whose call inspection can see: it completed.
  defmodule SeenNote do
    @behaviour Loom.Operation
    defdelegate execute(envelope, options), to: Note

    def inspect(envelope, _),
      do: Loom.Operation.result(envelope, :completed, %{}, receipt_ref: "seen")
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "reconcile"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 8,
    max_attempts: 3,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  defp start(answer) do
    ledger = :ets.new(:ledger, [:public, :set])

    start_supervised!(
      {Loom,
       [
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         fault_injection: true,
         operations: %{
           {"flaky", "1"} => %{
             module: Flaky,
             options: %{ledger: ledger, inspect: answer},
             effect: :idempotent_mutation
           },
           {"slow", "1"} => %{
             module: Flaky,
             options: %{ledger: ledger, inspect: answer, delay: 300},
             effect: :idempotent_mutation
           },
           {"decline", "1"} => %{module: Decline, options: %{}, effect: :idempotent_mutation},
           {"read", "1"} => %{module: Read, options: %{}, effect: :read_only},
           {"note", "1"} => %{
             module: Note,
             options: %{owner: self()},
             effect: :idempotent_mutation,
             journaled: true
           },
           {"seen-note", "1"} => %{
             module: SeenNote,
             options: %{owner: self()},
             effect: :idempotent_mutation,
             journaled: true
           }
         }
       ]}
    )
  end

  # A run whose first attempt really failed but reported :uncertain.
  defp uncertain_run(i) do
    {:ok, _} = Loom.Testing.inject_fault(i, %{kind: :outcome, step: "pay", outcome: :uncertain})

    d =
      Loom.Workflow.new("uncertain",
        definition_version: "1",
        policy_version: "1",
        limits: @limits
      )
      |> Loom.Workflow.operation("pay", "flaky", "1", input: %{})
      |> Loom.Workflow.gate("after", "review", dependencies: ["pay"])

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "u", "u", %{}))

    {:ok, snap} = Loom.Testing.await_status(i, @context, run, :suspended)
    assert [%{status: :uncertain}, _] = snap.steps
    {run, snap}
  end

  defp attempt(snap), do: hd(hd(snap.steps).attempts).attempt_id

  # Inspects the attempt and waits until the check has recorded its outcome.
  defp check(i, run) do
    {:ok, snap} = Loom.get(i, @context, run)

    {:ok, _} =
      Loom.reconcile(
        i,
        @context,
        Loom.Workflow.reconciliation(snap, "pay", attempt(snap), "inspect")
      )

    Enum.find_value(1..200, fn _ ->
      {:ok, s} = Loom.get(i, @context, run)
      status = get_in(hd(hd(s.steps).attempts), [:reconciliation, :status])
      (status == :checked && s) || (Process.sleep(25) && nil)
    end) || flunk("the inspection never finished")
  end

  test "an attempt inspected as safely retryable is retried and the run goes on" do
    i = start(:safely_retryable)
    {run, _} = uncertain_run(i)
    snap = check(i, run)
    assert snap.continuation.retry.eligible

    assert {:ok, _} =
             Loom.retry(i, @context, Loom.Workflow.retry(snap, "pay", attempt(snap), "retry"))

    {:ok, waiting} = Loom.Testing.await_status(i, @context, run, :waiting_for_approval)
    assert [%{status: :completed}, %{status: :waiting_gate}] = waiting.steps
  end

  test "a read-only attempt without inspection is safe to retry by its declared effect" do
    i = start(:safely_retryable)
    {:ok, _} = Loom.Testing.inject_fault(i, %{kind: :outcome, step: "pay", outcome: :uncertain})

    d =
      Loom.Workflow.new("read", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("pay", "read", "1", input: %{})

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "r", "r", %{}))

    {:ok, _} = Loom.Testing.await_status(i, @context, run, :suspended)
    snap = check(i, run)
    checked = hd(hd(snap.steps).attempts).reconciliation
    assert checked.outcome == :safely_retryable and checked.supported

    assert {:ok, _} =
             Loom.retry(i, @context, Loom.Workflow.retry(snap, "pay", attempt(snap), "r"))

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed)
    assert hd(done.steps).output == %{"read" => true}
  end

  test "an attempt inspected as failed is not retryable; the run stays suspended until cancelled" do
    i = start(:as_executed)
    {run, _} = uncertain_run(i)
    snap = check(i, run)
    assert snap.status == :suspended
    assert hd(snap.steps).status == :failed
    refute snap.continuation.retry.eligible

    assert {:error, %{code: :attempt_not_retryable}} =
             Loom.retry(i, @context, Loom.Workflow.retry(snap, "pay", attempt(snap), "retry"))

    assert {:ok, _} =
             Loom.cancel(i, @context, Loom.Workflow.cancellation(snap, "stop", "operator"))

    assert {:ok, %{status: :cancelled}} =
             Loom.Testing.await_status(i, @context, run, :cancelled)
  end

  test "cancel is refused while the effect is unknown, and accepted once inspected" do
    i = start(:as_executed)
    {run, snap} = uncertain_run(i)

    assert {:error, %{code: :workflow_not_active}} =
             Loom.cancel(i, @context, Loom.Workflow.cancellation(snap, "early", "operator"))

    snap = check(i, run)

    assert {:ok, _} =
             Loom.cancel(i, @context, Loom.Workflow.cancellation(snap, "late", "operator"))

    assert {:ok, %{status: :cancelled}} =
             Loom.Testing.await_status(i, @context, run, :cancelled)
  end

  # A step that failed for good blocks resuming and retrying the run; an
  # attempt inspected as safe to repeat must not also block cancelling it.
  test "a run with a failed step and an attempt safe to repeat can be cancelled" do
    i = start(:safely_retryable)
    {:ok, _} = Loom.Testing.inject_fault(i, %{kind: :outcome, step: "pay", outcome: :uncertain})

    d =
      Loom.Workflow.new("stuck", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("pay", "slow", "1", input: %{})
      |> Loom.Workflow.operation("ship", "decline", "1", input: %{})

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "s", "s", %{}))

    {:ok, _} = Loom.Testing.await_status(i, @context, run, :suspended)

    # ship failed for good while pay was still running.
    {:ok, s} = Loom.get(i, @context, run)
    assert Enum.find(s.steps, &(&1.id == "ship")).status == :failed

    snap = check(i, run)
    refute snap.continuation.retry.eligible

    assert {:ok, _} =
             Loom.cancel(i, @context, Loom.Workflow.cancellation(snap, "stop", "operator"))

    {:ok, _} = Loom.Testing.await_status(i, @context, run, :cancelled)
  end

  # Flow control's cancel_in_progress supersedes the older run of a key. One
  # suspended on an uncertain attempt has nothing running: it ends at once when
  # its effects are settled, and otherwise stays suspended for an operator.
  defp superseding(i, id) do
    d =
      Loom.Workflow.new("superseded",
        definition_version: "1",
        policy_version: "1",
        limits: @limits,
        flow: Loom.Workflow.flow(["k"], max_running: 1, strategy: :cancel_in_progress)
      )
      |> Loom.Workflow.operation("pay", "flaky", "1", input: %{})

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, %{"k" => "one"}))

    run
  end

  test "a superseded run suspended on an unknown effect waits for an operator" do
    i = start(:as_executed)
    {:ok, _} = Loom.Testing.inject_fault(i, %{kind: :outcome, step: "pay", outcome: :uncertain})
    older = superseding(i, "older")
    {:ok, _} = Loom.Testing.await_status(i, @context, older, :suspended)
    Loom.Testing.clear_faults(i)

    newer = superseding(i, "newer")
    Process.sleep(300)
    assert {:ok, %{status: :suspended}} = Loom.get(i, @context, older)
    assert {:ok, %{status: :held}} = Loom.get(i, @context, newer)

    # Inspected, it can be cancelled; then the newer run starts.
    snap = check(i, older)

    assert {:ok, _} =
             Loom.cancel(i, @context, Loom.Workflow.cancellation(snap, "stop", "operator"))

    {:ok, _} = Loom.Testing.await_status(i, @context, older, :cancelled)
    {:ok, _} = Loom.Testing.await_status(i, @context, newer, :completed)
  end

  test "a superseded run suspended with its effects settled ends at once" do
    i = start(:as_executed)
    {:ok, _} = Loom.Testing.inject_fault(i, %{kind: :outcome, step: "pay", outcome: :uncertain})
    older = superseding(i, "older")
    {:ok, _} = Loom.Testing.await_status(i, @context, older, :suspended)
    Loom.Testing.clear_faults(i)
    check(i, older)

    newer = superseding(i, "newer")
    {:ok, _} = Loom.Testing.await_status(i, @context, older, :cancelled)
    {:ok, _} = Loom.Testing.await_status(i, @context, newer, :completed)
  end

  # Inspection settled the attempt: its effect no longer matters, whether or
  # not it is retried. Once its run is cancelled nothing will retry it, so it
  # must not keep an outstanding-operation slot (or new work is denied forever).
  test "an attempt inspected as safe to repeat releases its outstanding slot" do
    i = start(:safely_retryable)
    {run, _} = uncertain_run(i)
    {:ok, current} = Loom.outstanding_capacity(i, @context)

    {:ok, _} =
      Loom.set_outstanding_capacity(i, @context, %{
        schema_version: 1,
        command_id: "one",
        expected_revision: current.revision,
        max_outstanding: 1,
        reason: "one at a time"
      })

    snap = check(i, run)
    assert hd(hd(snap.steps).attempts).capacity.status == :released

    assert {:ok, _} =
             Loom.cancel(i, @context, Loom.Workflow.cancellation(snap, "stop", "operator"))

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :cancelled)
    assert hd(hd(done.steps).attempts).capacity.status == :released

    d =
      Loom.Workflow.new("next", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("read", "read", "1", input: %{})

    {:ok, %{workflow_id: next}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "n", "n", %{}))

    assert {:ok, _} = Loom.Testing.await_status(i, @context, next, :completed)
  end

  # Safe to repeat says nothing about cost: the reservation stays until evidence
  # comes, and an inspection can still bring it after the run ended.
  test "an attempt safe to repeat keeps its budget until an inspection reports its cost" do
    ledger = :ets.new(:ledger, [:public, :set])

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         budget_microunits: 100,
         operations: %{
           {"metered", "1"} => %{
             module: Metered,
             options: %{ledger: ledger},
             effect: :idempotent_mutation,
             reserve_microunits: 2
           }
         }}
      )

    d =
      Loom.Workflow.new("metered",
        definition_version: "1",
        policy_version: "1",
        limits: %{@limits | max_cost_microunits: 10}
      )
      |> Loom.Workflow.operation("pay", "metered", "1", input: %{})

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "m", "m", %{}))

    {:ok, _} = Loom.Testing.await_status(i, @context, run, :suspended)
    snap = check(i, run)
    {:ok, _} = Loom.cancel(i, @context, Loom.Workflow.cancellation(snap, "stop", "done"))
    {:ok, ended} = Loom.Testing.await_status(i, @context, run, :cancelled)

    assert %{status: :uncertain, capacity: %{status: :released}, budget: %{status: :reserved}} =
             hd(hd(ended.steps).attempts)

    :ets.insert(ledger, {:cost, 1})

    {:ok, _} =
      Loom.reconcile(
        i,
        @context,
        Loom.Workflow.reconciliation(ended, "pay", attempt(ended), "cost")
      )

    settled =
      Enum.find_value(1..200, fn _ ->
        {:ok, s} = Loom.get(i, @context, run)
        a = hd(hd(s.steps).attempts)
        (a.budget.status != :reserved && {s, a}) || (Process.sleep(25) && nil)
      end)

    assert {%{status: :cancelled}, %{budget: %{status: :settled, usage_microunits: 1}}} = settled
  end

  test "a run with a step failed on a lost journaled call can be cancelled" do
    i = start(:safely_retryable)
    lost_call_cancelled(i, "note")
  end

  # The cancelled run ended with note's attempt uncertain: it still holds an
  # outstanding-operation slot, until something settles it.
  test "an uncertain attempt of an ended run can be inspected, which releases its slot" do
    i = start(:safely_retryable)
    run = lost_call_cancelled(i, "seen-note")
    {:ok, snap} = Loom.get(i, @context, run)
    note = Enum.find(snap.steps, &(&1.id == "note"))
    [attempt] = note.attempts
    assert attempt.capacity.status == :held

    {:ok, _} =
      Loom.reconcile(
        i,
        @context,
        Loom.Workflow.reconciliation(snap, "note", attempt.attempt_id, "late")
      )

    done =
      Enum.find_value(1..200, fn _ ->
        {:ok, s} = Loom.get(i, @context, run)
        [a] = Enum.find(s.steps, &(&1.id == "note")).attempts
        (a.reconciliation.status == :checked && s) || (Process.sleep(25) && nil)
      end) || flunk("the inspection never finished")

    # The attempt is settled; the run and its steps stay as they ended.
    after_note = Enum.find(done.steps, &(&1.id == "note"))
    assert [%{status: :completed, capacity: %{status: :released}}] = after_note.attempts
    assert done.status == :cancelled and after_note.status == note.status
  end

  test "an operator can resolve an uncertain attempt of an ended run, which releases its slot" do
    i = start(:safely_retryable)
    run = lost_call_cancelled(i, "note")
    {:ok, snap} = Loom.get(i, @context, run)
    note = Enum.find(snap.steps, &(&1.id == "note"))
    [attempt] = note.attempts

    # Nothing can inspect it.
    assert {:error, %{code: :inspection_unsupported}} =
             Loom.reconcile(
               i,
               @context,
               Loom.Workflow.reconciliation(snap, "note", attempt.attempt_id, "late")
             )

    resolution = %{
      command_id: "settle-note",
      workflow_id: run,
      step_id: "note",
      outcome: :failed,
      reason: "checked the ledger by hand"
    }

    assert {:ok, _} = Loom.resolve_step(i, @context, resolution)
    # The same command returns the same receipt.
    assert {:ok, _} = Loom.resolve_step(i, @context, resolution)

    {:ok, done} = Loom.get(i, @context, run)
    after_note = Enum.find(done.steps, &(&1.id == "note"))
    assert [%{status: :failed, capacity: %{status: :released}}] = after_note.attempts
    assert done.status == :cancelled and after_note.status == note.status

    # Settled: the run has simply ended.
    assert {:error, %{code: :workflow_not_active}} =
             Loom.resolve_step(i, @context, %{resolution | command_id: "again"})
  end

  # A journaled step whose worker dies mid-call while the run is already
  # stopping is not retried: the step fails and its attempt stays uncertain.
  # Nothing will run that attempt again, so it must not keep the run, once
  # suspended by another step, from being cancelled.
  defp lost_call_cancelled(i, note) do
    {:ok, _} = Loom.Testing.inject_fault(i, %{kind: :outcome, step: "pay", outcome: :uncertain})

    {:ok, _} =
      Loom.Testing.inject_fault(i, %{kind: :crash, key: "call", at: :after_call, step: "note"})

    d =
      Loom.Workflow.new("lost", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("pay", "slow", "1", input: %{})
      |> Loom.Workflow.operation("note", note, "1", input: %{})
      |> Loom.Workflow.operation("ship", "decline", "1", input: %{})

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "l", "l", %{}))

    # The call is lost only once ship has failed and the run is stopping.
    assert_receive {:note, note_worker}, 5_000

    Enum.find_value(1..400, fn _ ->
      {:ok, s} = Loom.get(i, @context, run)

      Enum.any?(s.steps, &(&1.id == "ship" and &1.status == :failed)) ||
        (Process.sleep(25) && nil)
    end) || flunk("ship never failed")

    send(note_worker, :go)
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :suspended)
    {:ok, s} = Loom.get(i, @context, run)
    note = Enum.find(s.steps, &(&1.id == "note"))
    assert note.status == :failed
    assert [%{status: :uncertain}] = note.attempts

    # pay is safe to repeat, but ship failed for good: no resume, no retry.
    snap = check(i, run)
    refute snap.continuation.retry.eligible

    assert {:error, %{code: :incomplete_operation}} =
             Loom.resume(i, @context, Loom.Workflow.resumption(snap, "go-on"))

    {:ok, snap} = Loom.get(i, @context, run)

    assert {:ok, _} =
             Loom.cancel(i, @context, Loom.Workflow.cancellation(snap, "stop", "operator"))

    {:ok, _} = Loom.Testing.await_status(i, @context, run, :cancelled)
    run
  end
end
