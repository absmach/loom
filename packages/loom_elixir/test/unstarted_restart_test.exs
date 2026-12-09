# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomUnstartedRestartTest do
  # A restart that suspends its runs (restart_recovery: :explicit) leaves a
  # remote attempt no worker started cancelled with Loom's not-started proof, not
  # uncertain: no worker had permission to execute it, so nothing can have run,
  # and resume runs the step again without anyone inspecting or resolving it.
  # Needs durable storage (PostgreSQL).
  use ExUnit.Case, async: false
  @moduletag :postgres
  require Record

  Record.defrecordp(
    :execution,
    Record.extract(:execution, from: "../../apps/loom_store/include/loom_store.hrl")
  )

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule NeverHere do
    @behaviour Loom.Operation
    def execute(_, _), do: raise("a remote step ran in the instance")
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "unstarted-restart"},
    actor: %{id: "worker", authority_ref: "grant"}
  }

  # One of each: what never started uses up no limit.
  @limits %{
    max_steps: 1,
    max_attempts: 1,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    spec = [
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
        }
      }
    ]

    i = start(spec)
    %{i: i, spec: spec, run: submit(i)}
  end

  defp start(spec, extra \\ []),
    do: start_supervised!(Supervisor.child_spec({Loom, spec ++ extra}, id: :loom))

  defp restart(spec) do
    :ok = stop_supervised(:loom)
    start(spec, restart_recovery: :explicit)
  end

  defp submit(i) do
    d =
      Loom.Workflow.new("remote", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("r", "remote", "1", input: %{})

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "run", "run", %{}))

    run
  end

  defp offered(i, run) do
    Enum.find_value(1..200, fn _ ->
      case Loom.Workers.pending(i, @context, %{workflow_id: run}) do
        {:ok, %{attempts: [%{attempt_id: a}]}} -> a
        _ -> Process.sleep(50) && nil
      end
    end) || flunk("no attempt offered")
  end

  defp command(run, attempt, claim), do: %{workflow_id: run, attempt_id: attempt, claim_id: claim}

  defp suspended(i, run) do
    {:ok, snap} = Loom.Testing.await_status(i, @context, run, :suspended, timeout: 10_000)
    snap
  end

  # Resumes and serves the step's next attempt to a worker that finishes it.
  defp resume_and_finish(i, run, snap, first) do
    assert snap.continuation.eligible
    {:ok, _} = Loom.resume(i, @context, Loom.Workflow.resumption(snap, "go-on"))
    next = offered(i, run)
    assert next != first
    worker = command(run, next, "next")
    assert {:ok, _} = Loom.Workers.claim(i, @context, worker)
    assert {:ok, _} = Loom.Workers.start(i, @context, worker)

    assert {:ok, _} =
             Loom.Workers.complete(
               i,
               @context,
               Map.merge(worker, %{outcome: :completed, output: %{"ok" => true}, receipt_ref: "w"})
             )

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)

    assert [:cancelled, :completed] =
             hd(done.steps).attempts |> Enum.sort_by(& &1.number) |> Enum.map(& &1.status)
  end

  test "an attempt no worker claimed is cancelled, and resume runs the step", c do
    first = offered(c.i, c.run)
    i = restart(c.spec)
    snap = suspended(i, c.run)
    # Nothing moves a suspended run on: the revision read is the one to resume.
    Process.sleep(500)
    {:ok, %{events: events}} = Loom.events(i, @context, c.run, limit: 100)
    assert List.last(events).type == "workflow_suspended"
    assert [%{status: :cancelled, attempt_id: ^first}] = hd(snap.steps).attempts
    resume_and_finish(i, c.run, snap, first)
  end

  test "an attempt claimed but never started is cancelled; its claim is good for nothing", c do
    first = offered(c.i, c.run)
    gone = command(c.run, first, "gone")
    assert {:ok, _} = Loom.Workers.claim(c.i, @context, gone)
    i = restart(c.spec)
    snap = suspended(i, c.run)
    assert [%{status: :cancelled}] = hd(snap.steps).attempts
    assert {:error, _} = Loom.Workers.start(i, @context, gone)
    resume_and_finish(i, c.run, snap, first)
  end

  test "an attempt a worker started stays uncertain", c do
    first = offered(c.i, c.run)
    started = command(c.run, first, "started")
    assert {:ok, _} = Loom.Workers.claim(c.i, @context, started)
    assert {:ok, _} = Loom.Workers.start(c.i, @context, started)
    i = restart(c.spec)
    snap = suspended(i, c.run)
    assert [%{status: :uncertain}] = hd(snap.steps).attempts
    refute snap.continuation.eligible
  end

  # Suspended before this rule: the attempt is uncertain with no proof. An
  # inspection finds that no worker ever started it.
  test "reconcile settles an uncertain attempt no worker started", c do
    first = offered(c.i, c.run)
    i = restart(c.spec)
    suspended(i, c.run)
    store = :loom_services.store(:loom_instance.options(i))

    :loom_store.transaction(store, fn ->
      {:ok, e} = :loom_store.get(store, :executions, first)
      result = execution(e, :result)
      remote = Map.drop(result.remote_worker, [:not_started, :cancel_requested, :reported_result])

      result =
        result
        |> Map.drop([:operation_result, :budget_usage, :budget_receipt])
        |> Map.put(:remote_worker, remote)

      :ok = :loom_store.put(store, :executions, execution(e, status: :uncertain, result: result))
    end)

    {:ok, snap} = Loom.get(i, @context, c.run)
    assert [%{status: :uncertain}] = hd(snap.steps).attempts
    refute snap.continuation.eligible

    {:ok, _} =
      Loom.reconcile(i, @context, Loom.Workflow.reconciliation(snap, "r", first, "inspect"))

    snap =
      Enum.find_value(1..200, fn _ ->
        {:ok, s} = Loom.get(i, @context, c.run)
        a = hd(hd(s.steps).attempts)
        (a.reconciliation.status == :checked && s) || (Process.sleep(25) && nil)
      end) || flunk("never inspected")

    assert [%{status: :cancelled}] = hd(snap.steps).attempts
    resume_and_finish(i, c.run, snap, first)
  end
end
