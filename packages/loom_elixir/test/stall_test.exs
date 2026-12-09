# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomStallTest do
  # Stalled-run notifications, driven by the virtual clock: an approval, a signal
  # wait and a long-running run each notify once when they pass their threshold.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Operation do
    @behaviour Loom.Operation
    def execute(envelope, _), do: Loom.Operation.result(envelope, :completed, %{})
  end

  defmodule Recorder do
    @behaviour Loom.Notifier
    def notify(package, %{owner: owner}) do
      send(owner, {:notified, package})
      :ok
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "stall"},
    actor: %{id: "user", authority_ref: "grant"}
  }
  @hour 3_600_000

  setup do
    Loom.Clock.virtual()
    on_exit(fn -> :loom_clock.virtual(false) end)
    entry = %{module: Operation, options: %{}, effect: :read_only}

    i =
      start_supervised!(
        {Loom,
         id: "stall-#{System.unique_integer([:positive])}",
         storage: :ets,
         authorization: %{module: Policy, options: %{}},
         operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry},
         notification: %{
           types: [:run_stalled],
           adapter: Recorder,
           adapter_options: %{owner: self()},
           poll_ms: 20,
           stalled: %{
             approval_ms: @hour,
             signal_ms: 2 * @hour,
             run_ms: 3 * @hour,
             check_ms: 1_000
           }
         }}
      )

    %{i: i}
  end

  defp stalled(reason, run) do
    receive do
      {:notified, %{type: :run_stalled, workflow_id: ^run, stall: %{reason: ^reason}} = p} -> p
    after
      3_000 -> flunk("no #{reason} stall for #{run}: #{inspect(Process.info(self(), :messages))}")
    end
  end

  defp await_step(i, run, status) do
    Enum.find_value(1..200, fn _ ->
      {:ok, snapshot} = Loom.get(i, @context, run)
      if hd(snapshot.steps).status == status, do: snapshot, else: Process.sleep(20) && nil
    end) || flunk("step never reached #{status}")
  end

  test "approval, signal and run stalls notify once each", %{i: i} do
    limits = %{
      max_steps: 2,
      max_attempts: 1,
      max_duration_ms: 7 * 24 * @hour,
      max_output_bytes: 4096,
      max_cost_microunits: 0
    }

    gate =
      Loom.Workflow.new("approval", definition_version: "1", policy_version: "1", limits: limits)
      |> Loom.Workflow.gate("approve", "review")

    {:ok, %{workflow_id: gated}} =
      Loom.submit(i, @context, Loom.Workflow.submission(gate, "g", "g", %{}))

    {:ok, _} =
      Loom.Testing.await_status(i, @context, gated, :waiting_for_approval, timeout: 5_000)

    waiting =
      Loom.Workflow.new("signal-wait",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 1,
          max_attempts: 1,
          max_duration_ms: 7 * 24 * @hour,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.wait("hold", "go", 24 * @hour)

    {:ok, %{workflow_id: signal}} =
      Loom.submit(i, @context, Loom.Workflow.submission(waiting, "s", "s", %{}))

    # The signal wait must have begun before the clock moves.
    await_step(i, signal, :waiting_signal)

    # Under every threshold: nothing yet.
    {:ok, _} = Loom.Clock.advance(@hour - 60_000)
    refute_receive {:notified, _}, 300

    {:ok, _} = Loom.Clock.advance(2 * 60_000)
    approval = stalled(:approval, gated)
    assert approval.step_id == "approve" and approval.stall.threshold_ms == @hour
    assert approval.stall.since_unix_ms <= approval.at_unix_ms - @hour

    # Later checks of the same wait record nothing new.
    {:ok, _} = Loom.Clock.advance(10_000)
    refute_receive {:notified, %{stall: %{reason: :approval}}}, 300

    {:ok, _} = Loom.Clock.advance(@hour)
    assert stalled(:signal, signal).step_id == "hold"

    {:ok, _} = Loom.Clock.advance(@hour)
    assert stalled(:run, gated).step_id in [nil, :null]
    assert stalled(:run, signal).stall.threshold_ms == 3 * @hour
    refute_receive {:notified, _}, 300
  end

  test "stall thresholds are validated with the instance" do
    for bad <- [%{}, %{approval_ms: 10}, %{run_ms: 60_000, unknown: 1}] do
      assert {:error, _} =
               Loom.start_link(
                 id: "bad-#{System.unique_integer([:positive])}",
                 storage: :ets,
                 authorization: %{module: Policy, options: %{}},
                 operations: %{},
                 notification: %{types: [:run_stalled], adapter: Recorder, stalled: bad}
               )
    end
  end
end
