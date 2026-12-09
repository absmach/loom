# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomRescheduleTimerTest do
  # An operator moves the timer of a sleeping or waiting step.
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Agent do
    def execute(envelope, %{owner: owner} = options) do
      send(owner, {:agent, envelope.attempt_id})
      :ok = Loom.Journal.sleep(options, "nap", 3_000_000)

      approval =
        case Loom.Journal.wait(options, "approval", "approved", 600_000) do
          {:ok, value} -> value
          :timeout -> "timed out"
        end

      Loom.Operation.result(envelope, :completed, %{"approval" => approval})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "reschedule"},
    actor: %{id: "operator", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 8,
    max_attempts: 3,
    max_duration_ms: 3_600_000,
    max_output_bytes: 256,
    max_cost_microunits: 0
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"agent", "1"} => %{
             module: Agent,
             options: %{owner: self()},
             effect: :read_only,
             journaled: true
           }
         }}
      )

    %{i: i}
  end

  defp new(name),
    do: Loom.Workflow.new(name, definition_version: "1", policy_version: "1", limits: @limits)

  defp submit(i, d, id) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, %{}))

    run
  end

  defp step(i, run, id) do
    {:ok, s} = Loom.get(i, @context, run)
    Enum.find(s.steps, &(&1.id == id))
  end

  defp waiting(i, run, id, status) do
    Enum.find_value(1..400, fn _ ->
      (step(i, run, id).status == status && step(i, run, id)) || (Process.sleep(25) && nil)
    end) || flunk("#{id} never became #{status}")
  end

  defp reschedule(i, run, step, timer) do
    Loom.reschedule_timer(
      i,
      @context,
      Map.merge(
        %{
          command_id: "move-#{System.unique_integer([:positive])}",
          workflow_id: run,
          step_id: step,
          reason: "operator decision"
        },
        timer
      )
    )
  end

  test "a long sleep step is woken now", %{i: i} do
    run = submit(i, new("sleep") |> Loom.Workflow.sleep("nap", 3_000_000), "sleep")
    %{sleep_deadline_unix_ms: old} = waiting(i, run, "nap", :sleeping)

    assert {:ok, %{accepted: true, deadline_unix_ms: now}} =
             reschedule(i, run, "nap", %{delay_ms: 0})

    assert now < old

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert %{"woke_at_unix_ms" => _} = hd(done.steps).output

    {:ok, %{events: events}} = Loom.events(i, @context, run)
    assert Enum.any?(events, &(&1.type == "workflow_timer_rescheduled"))
  end

  test "a wait given more time does not time out at its old time", %{i: i} do
    # Long enough to be moved before it ends on a busy machine.
    d = new("wait") |> Loom.Workflow.wait("review", "reviewed", 1_000, [], on_timeout: :continue)
    run = submit(i, d, "wait")
    waiting(i, run, "review", :waiting_signal)

    later = System.system_time(:millisecond) + 60_000

    assert {:ok, %{deadline_unix_ms: ^later}} =
             reschedule(i, run, "review", %{wake_at_unix_ms: later})

    Process.sleep(1_300)
    assert %{status: :waiting_signal, wait_deadline_unix_ms: ^later} = step(i, run, "review")

    # Moved to now, it times out as it would have.
    assert {:ok, _} = reschedule(i, run, "review", %{delay_ms: 0})
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"timed_out" => true}
  end

  test "a journaled step's sleep and wait are moved", %{i: i} do
    run = submit(i, new("agent") |> Loom.Workflow.operation("agent", "agent", "1"), "agent")
    assert_receive {:agent, _}, 5_000
    %{yield: %{key: "nap", deadline_unix_ms: old}} = waiting(i, run, "agent", :sleeping)

    # Past the run's deadline is clamped to it.
    assert {:ok, %{deadline_unix_ms: clamped}} =
             reschedule(i, run, "agent", %{delay_ms: 31_536_000_000})

    assert clamped > old
    assert %{yield: %{deadline_unix_ms: ^clamped}} = step(i, run, "agent")

    assert {:ok, _} = reschedule(i, run, "agent", %{delay_ms: 0})
    assert_receive {:agent, _}, 5_000
    %{yield: %{key: "approval"}} = waiting(i, run, "agent", :waiting_signal)

    soon = System.system_time(:millisecond) + 100
    assert {:ok, _} = reschedule(i, run, "agent", %{wake_at_unix_ms: soon})
    # The wait times out at the new time.
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"approval" => "timed out"}
  end

  test "only a step with a running timer can be moved", %{i: i} do
    run = submit(i, new("sleep") |> Loom.Workflow.sleep("nap", 3_000_000), "refused")
    waiting(i, run, "nap", :sleeping)

    assert {:error, %{code: :unknown_step}} = reschedule(i, run, "nope", %{delay_ms: 0})
    assert {:error, %{code: :invalid_input}} = reschedule(i, run, "nap", %{})

    assert {:error, %{code: :invalid_input}} =
             reschedule(i, run, "nap", %{delay_ms: 0, wake_at_unix_ms: 1})

    assert {:ok, _} = reschedule(i, run, "nap", %{delay_ms: 0})
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert {:error, %{code: :workflow_not_active}} = reschedule(i, run, "nap", %{delay_ms: 0})
  end
end
