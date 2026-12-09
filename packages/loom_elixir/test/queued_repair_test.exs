# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomQueuedRepairTest do
  # Stores written by v0.2.0 can hold a queued attempt no step will dispatch:
  # a pause that landed as a step was admitted gave the step a second attempt
  # and left the first queued. Each instance start cancels such attempts when
  # their run or step has finished, which frees the outstanding-operation slot
  # they held. A queued attempt its step may still take up is kept.
  use ExUnit.Case, async: false
  @moduletag :capture_log
  require Record

  Record.defrecordp(
    :execution,
    Record.extract(:execution, from: "../../apps/loom_store/include/loom_store.hrl")
  )

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Work do
    @behaviour Loom.Operation
    def execute(envelope, _),
      do: Loom.Operation.result(envelope, :completed, %{}, receipt_ref: "r")
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "queued-repair"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 4,
    max_attempts: 3,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    spec = [
      id: Loom.PostgresTestStorage.id(),
      storage: Loom.PostgresTestStorage.storage(),
      authorization: %{module: Policy, options: %{}},
      operations: %{{"work", "1"} => %{module: Work, options: %{}, effect: :read_only}}
    ]

    %{spec: spec}
  end

  defp start(spec), do: start_supervised!(Supervisor.child_spec({Loom, spec}, id: :loom))

  defp store(i), do: :loom_services.store(:loom_instance.options(i))

  # "a" works, then "w" waits for a signal that never comes.
  defp submit(i, id) do
    definition =
      Loom.Workflow.new("order", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("a", "work", "1", input: %{})
      |> Loom.Workflow.wait("w", "go", 600_000, ["a"])

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, %{}))

    run
  end

  defp step_task(i, run, step) do
    {:ok, p} = :loom_store.get(store(i), :projects, run)
    Map.fetch!(:loom_workflow.metadata(p).task_ids, step)
  end

  # An admitted attempt that was never invoked: it holds its capacity slot.
  defp plant(i, run, step) do
    store = store(i)
    id = :loom_store.next_id(store, "execution")
    now = System.system_time(:millisecond)

    queued =
      execution(
        id: id,
        project_id: run,
        task_id: step_task(i, run, step),
        attempt: 1,
        status: :queued,
        queued_at: now,
        heartbeat_at: now,
        result: %{capacity: %{reserved: true}}
      )

    :ok = :loom_store.put(store, :executions, queued)
    id
  end

  defp status(i, id) do
    {:ok, e} = :loom_store.get(store(i), :executions, id)
    execution(e, :status)
  end

  defp wait_for(i, run, step, status) do
    Enum.find_value(1..400, fn _ ->
      {:ok, s} = Loom.get(i, @context, run)
      ready = Enum.any?(s.steps, &(&1.id == step and &1.status == status))
      (ready && s) || (Process.sleep(25) && nil)
    end) || flunk("#{step} never #{status}")
  end

  test "a queued attempt of a finished step or run is cancelled; one still due is kept", c do
    i = start(c.spec)
    open = submit(i, "open")
    snap = wait_for(i, open, "w", :waiting_signal)
    {:ok, _} = Loom.cancel(i, @context, Loom.Workflow.cancellation(snap, "stop", "test"))
    {:ok, _} = Loom.Testing.await_status(i, @context, open, :cancelled)

    live = submit(i, "live")
    wait_for(i, live, "w", :waiting_signal)

    ended = plant(i, open, "w")
    finished_step = plant(i, live, "a")
    still_due = plant(i, live, "w")
    held = :loom_store.held_count(store(i))

    :ok = :loom_queued_repair.run(:loom_instance.options(i))

    assert {status(i, ended), status(i, finished_step), status(i, still_due)} ==
             {:cancelled, :cancelled, :queued}

    assert :loom_store.held_count(store(i)) == held - 2

    # Running it again changes nothing.
    :ok = :loom_queued_repair.run(:loom_instance.options(i))
    assert :loom_store.held_count(store(i)) == held - 2
  end

  # v0.2.0 recorded an uncertain attempt that inspection found safe to repeat as
  # holding its slot, kept for good once its run ended. A start writes it again,
  # so the slot it recorded follows the current rule.
  @tag :postgres
  test "an instance start releases the slot an inspected attempt recorded", c do
    i = start(c.spec)
    run = submit(i, "inspected")
    snap = wait_for(i, run, "w", :waiting_signal)
    {:ok, _} = Loom.cancel(i, @context, Loom.Workflow.cancellation(snap, "stop", "test"))
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :cancelled)

    store = store(i)
    id = :loom_store.next_id(store, "execution")
    now = System.system_time(:millisecond)
    certificate = %{outcome: :safely_retryable, output: %{}, receipt_ref: "r"}

    inspected =
      execution(
        id: id,
        project_id: run,
        task_id: step_task(i, run, "a"),
        attempt: 2,
        status: :uncertain,
        queued_at: now,
        heartbeat_at: now,
        result: %{
          capacity: %{reserved: true},
          intent: %{},
          reconciliation: %{status: :checked, outcome: :safely_retryable},
          operation_result: certificate
        }
      )

    :ok = :loom_store.put(store, :executions, inspected)
    released = :loom_store.held_count(store)

    # The row as v0.2.0 wrote it.
    {:loom_store_pg, %{instance: instance}} = store

    :loom_store.transaction(store, fn ->
      {:ok, 1} =
        :loom_pg_tx.query(
          store,
          "UPDATE loom.attempts SET capacity_held=true WHERE instance_id=$1 AND attempt_id=$2",
          [instance, id]
        )
    end)

    assert :loom_store.held_count(store) == released + 1

    :ok = stop_supervised(:loom)
    i = start(c.spec)

    Enum.find_value(1..200, fn _ ->
      :loom_store.held_count(store(i)) == released || (Process.sleep(25) && nil)
    end) || flunk("the slot was never released")

    assert status(i, id) == :uncertain
  end

  @tag :postgres
  test "an instance start cancels them", c do
    i = start(c.spec)
    run = submit(i, "restart")
    wait_for(i, run, "w", :waiting_signal)
    orphan = plant(i, run, "a")
    held = :loom_store.held_count(store(i))

    :ok = stop_supervised(:loom)
    i = start(c.spec)
    wait_for(i, run, "w", :waiting_signal)
    assert status(i, orphan) == :cancelled
    assert :loom_store.held_count(store(i)) == held - 1

    # The run is no longer held up: it can be cancelled. Recovery may save it
    # once more after the step is reattached, so cancel the latest revision.
    Enum.find_value(1..40, fn _ ->
      {:ok, snap} = Loom.get(i, @context, run)

      case Loom.cancel(i, @context, Loom.Workflow.cancellation(snap, "stop", "test")) do
        {:ok, _} -> true
        {:error, %{code: :stale_revision}} -> Process.sleep(25) && nil
      end
    end) || flunk("never cancelled")

    {:ok, _} = Loom.Testing.await_status(i, @context, run, :cancelled)
  end
end
