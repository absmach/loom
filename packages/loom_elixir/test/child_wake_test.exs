# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomChildWakeTest do
  # A run waiting on a child run must not keep reading the store ten times a
  # second: its poll backs off while nothing changes, and the child's end wakes
  # it at once. Thousands of waiting parents would otherwise saturate the store.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Echo do
    @behaviour Loom.Operation
    def execute(envelope, _), do: Loom.Operation.result(envelope, :completed, envelope.input)
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "child-wake"},
    actor: %{id: "operator", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 8,
    max_attempts: 1,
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
           operations: %{{"echo", "1"} => %{module: Echo, options: %{}, effect: :read_only}}
         ]}
      )

    on_exit(fn -> :erlang.trace_pattern({:loom_children, :tick, 2}, false, [:call_count]) end)
    %{i: i}
  end

  test "a parent waiting on its child backs off its poll and wakes when the child ends", %{i: i} do
    child =
      Loom.Workflow.new("wake-child",
        definition_version: "1",
        policy_version: "1",
        limits: @limits
      )
      |> Loom.Workflow.wait("hold", "go", 600_000)

    parent =
      Loom.Workflow.new("wake-parent",
        definition_version: "1",
        policy_version: "1",
        limits: @limits
      )
      |> Loom.Workflow.child("c", child, %{})
      |> Loom.Workflow.operation("after", "echo", "1", dependencies: ["c"], input: %{})

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(parent, "p", "p", %{}))

    kid = waiting_child(i)

    Code.ensure_loaded!(:loom_children)
    :erlang.trace_pattern({:loom_children, :tick, 2}, true, [:call_count])
    Process.sleep(3_000)
    {:call_count, polls} = :erlang.trace_info({:loom_children, :tick, 2}, :call_count)

    # 100 ms polling would be about 30; backing off to 1 s, it is a handful.
    assert polls <= 8, "the waiting parent polled #{polls} times in 3 s"

    {:ok, snap} = Loom.get(i, @context, kid)

    {:ok, _} =
      Loom.signal(i, @context, %{
        schema_version: 1,
        command_id: "go",
        workflow_id: kid,
        expected_revision: snap.revision,
        step_id: "hold",
        signal_name: "go",
        value: %{}
      })

    signalled = System.monotonic_time(:millisecond)
    {:ok, _} = Loom.Testing.await_status(i, @context, kid, :completed, timeout: 10_000)
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)

    # The parent saw its child end without waiting for its next (1 s) poll.
    took = System.monotonic_time(:millisecond) - signalled
    assert took < 700, "the parent finished #{took} ms after its child was signalled"
  end

  defp waiting_child(i) do
    Enum.find_value(1..200, fn _ ->
      {:ok, list} = Loom.list(i, @context, search: "wake-child")

      with [%{workflow_id: id}] <- list.workflows,
           {:ok, snap} <- Loom.get(i, @context, id),
           %{status: :waiting_signal} <- Enum.find(snap.steps, &(&1.id == "hold")) do
        id
      else
        _ -> Process.sleep(25) && nil
      end
    end) || flunk("the child never waited")
  end
end
