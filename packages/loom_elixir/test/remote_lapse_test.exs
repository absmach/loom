# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomRemoteLapseTest do
  # A remote worker that claims an attempt and disappears before starting it
  # never had permission to execute: when its lease lapses, the claim is
  # released and the same attempt is offered to the next worker. A worker that
  # started does have that permission, so its lapsed attempt stays a lost worker:
  # the host's inspect/2 may settle it, and failing that an operator states what
  # happened (resolve_step), so the run can always go on or end.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule NeverHere do
    @behaviour Loom.Operation
    def execute(_, _), do: raise("a remote step ran in the instance")
  end

  # The host can check the system the operation acted on.
  defmodule Checked do
    @behaviour Loom.Operation
    def execute(_, _), do: raise("a remote step ran in the instance")

    def inspect(envelope, _),
      do: Loom.Operation.result(envelope, :completed, %{"checked" => true}, receipt_ref: "host")
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "remote-lapse"},
    actor: %{id: "worker", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 4,
    max_attempts: 3,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         [
           id: Loom.PostgresTestStorage.id(),
           storage: Loom.PostgresTestStorage.storage(),
           authorization: %{module: Policy, options: %{}},
           operations: %{
             {"remote", "1"} => %{
               module: NeverHere,
               options: %{},
               effect: :idempotent_mutation,
               dispatch: :remote,
               lease_ms: 3000
             },
             {"checked", "1"} => %{
               module: Checked,
               options: %{},
               effect: :idempotent_mutation,
               dispatch: :remote,
               lease_ms: 3000
             }
           }
         ]}
      )

    %{i: i, run: submit(i, "remote", "lapse")}
  end

  defp submit(i, op, id) do
    d =
      Loom.Workflow.new("remote", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("r", op, "1", input: %{})

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, %{}))

    run
  end

  # A worker that starts the attempt, then is gone for good.
  defp lost(i, run) do
    attempt = offered(i, run)
    started = command(run, attempt, "started")
    assert {:ok, _} = Loom.Workers.claim(i, @context, started)
    assert {:ok, _} = Loom.Workers.start(i, @context, started)
    {:ok, snap} = Loom.Testing.await_status(i, @context, run, :suspended, timeout: 10_000)
    {attempt, snap}
  end

  defp inspect_attempt(i, run, attempt, id) do
    {:ok, snap} = Loom.get(i, @context, run)
    {:ok, _} = Loom.reconcile(i, @context, Loom.Workflow.reconciliation(snap, "r", attempt, id))

    Enum.find_value(1..200, fn _ ->
      {:ok, s} = Loom.get(i, @context, run)
      a = hd(hd(s.steps).attempts)
      (a.reconciliation.status == :checked && s) || (Process.sleep(25) && nil)
    end) || flunk("never inspected")
  end

  defp resolve(i, run, outcome, extra \\ %{}) do
    Loom.resolve_step(
      i,
      @context,
      Map.merge(
        %{
          schema_version: 1,
          command_id: "resolve-#{outcome}",
          workflow_id: run,
          step_id: "r",
          outcome: outcome,
          reason: "the worker's host is gone; checked by hand"
        },
        extra
      )
    )
  end

  defp offered(i, run, timeout \\ 10_000) do
    Enum.find_value(1..div(timeout, 50), fn _ ->
      case Loom.Workers.pending(i, @context, %{workflow_id: run}) do
        {:ok, %{attempts: [%{attempt_id: a}]}} -> a
        _ -> Process.sleep(50) && nil
      end
    end) || flunk("no attempt offered")
  end

  defp command(run, attempt, claim),
    do: %{workflow_id: run, attempt_id: attempt, claim_id: claim}

  test "a claim never started is released when its lease lapses", %{i: i, run: run} do
    attempt = offered(i, run)
    gone = command(run, attempt, "gone")
    assert {:ok, _} = Loom.Workers.claim(i, @context, gone)
    assert {:ok, %{attempts: []}} = Loom.Workers.pending(i, @context, %{workflow_id: run})

    # Offered again, as the same attempt, once the lease has lapsed.
    assert offered(i, run) == attempt
    {:ok, snap} = Loom.get(i, @context, run)
    assert snap.status == :running
    assert [%{status: :running}] = hd(snap.steps).attempts

    # The first worker's claim is no longer good for anything.
    assert {:error, _} = Loom.Workers.start(i, @context, gone)

    next = command(run, attempt, "next")
    assert {:ok, _} = Loom.Workers.claim(i, @context, next)
    assert {:ok, _} = Loom.Workers.start(i, @context, next)

    assert {:ok, _} =
             Loom.Workers.complete(
               i,
               @context,
               Map.merge(next, %{outcome: :completed, output: %{"ok" => true}, receipt_ref: "w"})
             )

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert [%{attempt_id: ^attempt, status: :completed}] = hd(done.steps).attempts
  end

  test "a completion without a start is refused as not started", %{i: i, run: run} do
    attempt = offered(i, run)
    worker = command(run, attempt, "eager")
    assert {:ok, _} = Loom.Workers.claim(i, @context, worker)
    done = Map.merge(worker, %{outcome: :completed, output: %{"ok" => true}, receipt_ref: "w"})

    assert {:error, %{code: :attempt_not_started}} = Loom.Workers.complete(i, @context, done)

    assert {:ok, _} = Loom.Workers.start(i, @context, worker)
    assert {:ok, _} = Loom.Workers.complete(i, @context, done)
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
  end

  test "a started attempt whose lease lapses is a lost worker", %{i: i, run: run} do
    attempt = offered(i, run)
    started = command(run, attempt, "started")
    assert {:ok, _} = Loom.Workers.claim(i, @context, started)
    assert {:ok, _} = Loom.Workers.start(i, @context, started)

    {:ok, snap} = Loom.Testing.await_status(i, @context, run, :suspended, timeout: 10_000)
    assert [%{status: :uncertain}] = hd(snap.steps).attempts
  end

  test "the host's inspect settles an attempt no worker reported on", %{i: i} do
    run = submit(i, "checked", "checked")
    {attempt, _} = lost(i, run)
    snap = inspect_attempt(i, run, attempt, "inspect")
    assert hd(hd(snap.steps).attempts).reconciliation.outcome == :completed

    {:ok, _} = Loom.resume(i, @context, Loom.Workflow.resumption(snap, "go-on"))
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"checked" => true}
  end

  test "an operator states that a lost attempt completed, and the run goes on", %{
    i: i,
    run: run
  } do
    {attempt, _} = lost(i, run)
    # Nothing can see what the worker did.
    snap = inspect_attempt(i, run, attempt, "inspect")
    assert hd(hd(snap.steps).attempts).reconciliation.outcome == :uncertain

    assert {:error, %{code: :incomplete_operation}} =
             Loom.cancel(i, @context, Loom.Workflow.cancellation(snap, "stop", "operator"))

    assert {:error, %{code: :step_not_resolvable}} = resolve(i, run, :skipped)
    assert {:ok, receipt} = resolve(i, run, :completed, %{output: %{"by_hand" => true}})
    assert {:ok, ^receipt} = resolve(i, run, :completed, %{output: %{"by_hand" => true}})

    {:ok, snap} = Loom.get(i, @context, run)
    assert [%{status: :completed}] = hd(snap.steps).attempts
    {:ok, %{events: events}} = Loom.events(i, @context, run, limit: 100)
    resolved = Enum.find(events, &(to_string(&1.type) == "workflow_step_resolved"))
    assert resolved.data["actor_id"] == "worker"
    assert resolved.data["attempt_id"] == attempt

    {:ok, _} = Loom.resume(i, @context, Loom.Workflow.resumption(snap, "go-on"))
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"by_hand" => true}
  end

  test "an operator states that a lost attempt failed, and the run can be cancelled", %{
    i: i,
    run: run
  } do
    {_, suspended} = lost(i, run)

    # Not yet: the refusal names what blocks it, an operation still unknown.
    assert {:error, %{code: :incomplete_operation}} =
             Loom.cancel(i, @context, Loom.Workflow.cancellation(suspended, "early", "operator"))

    assert {:ok, _} = resolve(i, run, :failed, %{output: %{"reason" => "worker gone"}})
    {:ok, snap} = Loom.get(i, @context, run)
    assert hd(snap.steps).status == :failed

    assert {:ok, _} =
             Loom.cancel(i, @context, Loom.Workflow.cancellation(snap, "stop", "operator"))

    {:ok, _} = Loom.Testing.await_status(i, @context, run, :cancelled, timeout: 10_000)
  end

  test "outside a suspended run, a step cannot be resolved as failed", %{i: i, run: run} do
    offered(i, run)
    assert {:error, %{code: :step_not_resolvable}} = resolve(i, run, :failed)
  end

  # The run waits for a report without polling the store every 100 ms: once
  # nothing has changed for a while it looks only every second, but a report
  # wakes it at once.
  test "a worker's report is taken up at once, however long the wait", %{i: i, run: run} do
    attempt = offered(i, run)
    worker = command(run, attempt, "slow")
    assert {:ok, _} = Loom.Workers.claim(i, @context, worker)
    assert {:ok, _} = Loom.Workers.start(i, @context, worker)
    Process.sleep(2_000)

    report = Map.merge(worker, %{outcome: :completed, output: %{"ok" => true}, receipt_ref: "w"})
    assert {:ok, _} = Loom.Workers.complete(i, @context, report)
    started = System.monotonic_time(:millisecond)
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 5_000)
    assert System.monotonic_time(:millisecond) - started < 400
  end
end
