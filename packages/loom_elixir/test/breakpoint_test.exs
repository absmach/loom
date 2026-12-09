# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomBreakpointTest do
  # A run pauses by itself at a breakpoint: before a step, or before a journaled
  # call; unpausing goes on and the breakpoint is used up.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Work do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:ran, envelope.input["step"]["name"]})
      Loom.Operation.result(envelope, :completed, %{"done" => true}, receipt_ref: "r")
    end
  end

  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      call = fn key ->
        {:ok, _} =
          Loom.Journal.step(options, key, :read_only, fn ->
            send(owner, {:called, key})
            {:ok, key}
          end)
      end

      call.("tool/search/1")
      call.("tool/refund/1")
      call.("tool/email/1")
      Loom.Operation.result(envelope, :completed, %{"ok" => true})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "breakpoints"},
    actor: %{id: "operator", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 8,
    max_attempts: 3,
    max_duration_ms: 600_000,
    max_output_bytes: 1024,
    max_cost_microunits: 0
  }

  setup do
    options = %{owner: self()}

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"work", "1"} => %{module: Work, options: options, effect: :read_only},
           {"agent", "1"} => %{
             module: Agent,
             options: options,
             effect: :read_only,
             journaled: true
           }
         }}
      )

    %{i: i}
  end

  defp new(name),
    do: Loom.Workflow.new(name, definition_version: "1", policy_version: "1", limits: @limits)

  defp work(d, id, deps),
    do: Loom.Workflow.operation(d, id, "work", "1", input: %{"name" => id}, dependencies: deps)

  defp submit(i, d, id, opts) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, %{}, opts))

    run
  end

  defp paused(i, run) do
    Enum.find_value(1..400, fn _ ->
      {:ok, s} = Loom.get(i, @context, run)
      (s.status == :paused && s) || (Process.sleep(25) && nil)
    end) || flunk("the run did not pause")
  end

  defp unpause(i, run) do
    {:ok, _} =
      Loom.unpause(i, @context, %{
        schema_version: 1,
        command_id: "go-#{System.unique_integer([:positive])}",
        workflow_id: run,
        reason: "looked at it"
      })
  end

  test "a run pauses before a step with a breakpoint, and goes on when unpaused", %{i: i} do
    d = new("steps") |> work("a", []) |> work("b", ["a"])
    run = submit(i, d, "steps", breakpoints: [%{step_id: "b"}])
    assert_receive {:ran, "a"}, 5_000

    s = paused(i, run)
    assert %{breakpoint: %{step_id: "b"}, actor_id: "loom"} = s.pause
    assert s.breakpoints == []
    assert Enum.find(s.steps, &(&1.id == "b")).attempts == []
    refute_received {:ran, "b"}

    {:ok, %{events: events}} = Loom.events(i, @context, run)
    assert Enum.any?(events, &(&1.type == "workflow_breakpoint_hit"))

    unpause(i, run)
    assert_receive {:ran, "b"}, 5_000
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
  end

  test "an agent stops before a matching journaled call and makes it once after", %{i: i} do
    d = new("agent") |> Loom.Workflow.operation("agent", "agent", "1")
    run = submit(i, d, "agent", breakpoints: [%{step_id: "agent", key_prefix: "tool/refund/"}])

    s = paused(i, run)
    assert %{breakpoint: %{step_id: "agent", key: "tool/refund/1"}} = s.pause
    assert_receive {:called, "tool/search/1"}, 5_000
    refute_received {:called, "tool/refund/1"}

    unpause(i, run)
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"ok" => true}
    assert_received {:called, "tool/refund/1"}
    assert_received {:called, "tool/email/1"}
    refute_received {:called, "tool/search/1"}
  end

  test "breakpoints on a live run are replaced, checked and cleared", %{i: i} do
    d = new("live") |> work("a", []) |> work("b", ["a"])
    run = submit(i, d, "live", breakpoints: [%{step_id: "a"}])
    paused(i, run)

    set = fn bps ->
      Loom.set_breakpoints(i, @context, %{
        command_id: "bp-#{System.unique_integer([:positive])}",
        workflow_id: run,
        breakpoints: bps
      })
    end

    assert {:error, %{code: :unknown_step}} = set.([%{step_id: "nope"}])
    assert {:ok, _} = set.([%{step_id: "b"}])
    {:ok, s} = Loom.get(i, @context, run)
    assert s.breakpoints == [%{step_id: "b"}]

    unpause(i, run)
    assert_receive {:ran, "a"}, 5_000
    paused(i, run)
    assert {:ok, _} = set.([])
    unpause(i, run)
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
  end

  # Setting breakpoints commits the run while its last step may be committing
  # too; whichever lands first, the run still finishes.
  test "a run whose last step finishes while breakpoints are set still completes", %{i: i} do
    runs =
      for n <- 1..30 do
        submit(i, new("race-#{n}") |> Loom.Workflow.sleep("nap", 20 + rem(n, 7)), "race-#{n}", [])
      end

    # Keep setting breakpoints on every run until all have finished (or 20 s).
    spinner =
      Task.async(fn ->
        deadline = System.monotonic_time(:millisecond) + 20_000

        Stream.iterate(1, &(&1 + 1))
        |> Enum.reduce_while(runs, fn k, live ->
          live =
            Enum.filter(live, fn run ->
              match?(
                {:ok, _},
                Loom.set_breakpoints(i, @context, %{
                  command_id: "bp-#{k}-#{run}",
                  workflow_id: run,
                  breakpoints: []
                })
              )
            end)

          if live == [] or System.monotonic_time(:millisecond) > deadline,
            do: {:halt, live},
            else: {:cont, live}
        end)
      end)

    Task.await(spinner, 30_000)

    for run <- runs do
      assert {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 5_000)
    end
  end
end
