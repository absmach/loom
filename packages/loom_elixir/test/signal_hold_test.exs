# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomSignalHoldTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # A step that runs until the test lets it finish.
  defmodule Gate do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner, name: name}) do
      send(owner, {:running, name, self()})

      receive do
        :go -> Loom.Operation.result(envelope, :completed, %{})
      end
    end
  end

  # Journaled code: a call that runs until the test lets it, then a wait in code.
  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      {:ok, _} =
        Loom.Journal.step(options, "work", :read_only, fn ->
          send(owner, {:running, "agent", self()})

          receive do
            :go -> {:ok, %{}}
          end
        end)

      reply = Loom.Journal.wait(options, "approval", "approved", 30_000)
      Loom.Operation.result(envelope, :completed, %{"reply" => inspect(reply)})
    end
  end

  # Journaled code that waits for the same signal twice, with a call between.
  defmodule Twice do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      first = Loom.Journal.wait(options, "first", "approved", 30_000)

      {:ok, _} =
        Loom.Journal.step(options, "work", :read_only, fn ->
          send(owner, {:running, "twice", self()})

          receive do
            :go -> {:ok, %{}}
          end
        end)

      second = Loom.Journal.wait(options, "second", "approved", 30_000)
      Loom.Operation.result(envelope, :completed, %{"r" => inspect({first, second})})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "hold"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 4,
    max_attempts: 1,
    max_duration_ms: 60_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    gate = fn name ->
      %{module: Gate, options: %{owner: self(), name: name}, effect: :read_only}
    end

    agent = %{module: Agent, options: %{owner: self()}, effect: :read_only, journaled: true}
    twice = %{module: Twice, options: %{owner: self()}, effect: :read_only, journaled: true}

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"work", "1"} => gate.("work"),
           {"after", "1"} => gate.("after"),
           {"agent", "1"} => agent,
           {"twice", "1"} => twice
         }}
      )

    %{i: i}
  end

  # work -> approve (a wait step) -> after: the run is still going once the wait closed.
  defp waiting_run(i, id) do
    definition =
      Loom.Workflow.new("hold", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("work", "work", "1")
      |> Loom.Workflow.wait("approve", "approved", 30_000, ["work"])
      |> Loom.Workflow.operation("after", "after", "1", dependencies: ["approve"])

    submit(i, definition, id)
  end

  defp agent_run(i, id) do
    definition =
      Loom.Workflow.new("hold-agent",
        definition_version: "1",
        policy_version: "1",
        limits: @limits
      )
      |> Loom.Workflow.operation("agent", "agent", "1")

    submit(i, definition, id)
  end

  defp submit(i, definition, id) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, %{}))

    run
  end

  defp revision(i, run) do
    {:ok, %{revision: revision}} = Loom.get(i, @context, run)
    revision
  end

  defp signal(i, run, step, command_id, extra \\ %{}) do
    Loom.signal(
      i,
      @context,
      Map.merge(
        %{
          schema_version: 1,
          command_id: command_id,
          workflow_id: run,
          expected_revision: revision(i, run),
          step_id: step,
          signal_name: "approved",
          value: %{"by" => command_id}
        },
        extra
      )
    )
  end

  defp running(step) do
    assert_receive {:running, ^step, pid}, 5_000
    pid
  end

  defp status(i, run, step) do
    {:ok, snapshot} = Loom.get(i, @context, run)
    Enum.find(snapshot.steps, &(&1.id == step)).status
  end

  test "a signal before its step waits says so, with the run's and the step's state", %{i: i} do
    run = waiting_run(i, "early")
    running("work")
    revision = revision(i, run)

    assert {:error,
            %{
              code: :signal_not_waiting,
              run_status: :active,
              revision: ^revision,
              step_status: :waiting_dependencies
            }} = signal(i, run, "approve", "early")
  end

  test "with wait_ms a signal is held until its step waits, then delivered", %{i: i} do
    run = waiting_run(i, "held")
    work = running("work")
    held = Task.async(fn -> signal(i, run, "approve", "held", %{wait_ms: 10_000}) end)
    # The step reaches its wait well after the signal came.
    Process.sleep(150)
    assert Task.yield(held, 0) == nil
    send(work, :go)

    assert {:ok, %{accepted: true}} = Task.await(held, 10_000)
    send(running("after"), :go)
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed)
    assert Enum.find(done.steps, &(&1.id == "approve")).output == %{"by" => "held"}
  end

  test "a held signal that its step does not wait for in time is refused", %{i: i} do
    run = waiting_run(i, "late")
    running("work")
    started = System.monotonic_time(:millisecond)

    assert {:error, %{code: :signal_not_waiting, step_status: :waiting_dependencies}} =
             signal(i, run, "approve", "late", %{wait_ms: 200})

    assert System.monotonic_time(:millisecond) - started >= 200
  end

  test "a wait that is over refuses for good, held or not", %{i: i} do
    run = waiting_run(i, "closed")
    send(running("work"), :go)
    assert {:ok, _} = signal(i, run, "approve", "first", %{wait_ms: 5_000})
    running("after")

    assert {:error, %{code: :wait_closed, run_status: :active, step_status: :completed}} =
             signal(i, run, "approve", "second")

    assert {:error, %{code: :wait_closed}} =
             signal(i, run, "approve", "third", %{wait_ms: 5_000})
  end

  test "an ended run refuses a signal as not active, even on a stale revision", %{i: i} do
    run = waiting_run(i, "ended")
    stale = revision(i, run)
    running("work")

    assert {:ok, _} =
             Loom.cancel(i, @context, %{
               schema_version: 1,
               command_id: "stop",
               workflow_id: run,
               expected_revision: revision(i, run),
               reason: "done"
             })

    {:ok, _} = Loom.Testing.await_status(i, @context, run, :cancelled)

    assert {:error, %{code: :workflow_not_active, run_status: :cancelled}} =
             signal(i, run, "approve", "after-end", %{expected_revision: stale})
  end

  test "a held signal is refused when the run ends while it waits", %{i: i} do
    run = waiting_run(i, "ending")
    running("work")
    held = Task.async(fn -> signal(i, run, "approve", "held", %{wait_ms: 10_000}) end)
    Process.sleep(100)

    assert {:ok, _} =
             Loom.cancel(i, @context, %{
               schema_version: 1,
               command_id: "stop",
               workflow_id: run,
               expected_revision: revision(i, run),
               reason: "done"
             })

    assert {:error, %{code: :workflow_not_active}} = Task.await(held, 10_000)
  end

  test "a signal for no step, or a name no step waits for, is refused for good", %{i: i} do
    run = waiting_run(i, "unknown")
    running("work")
    assert {:error, %{code: :unknown_step}} = signal(i, run, "nope", "a")

    assert {:error, %{code: :unknown_signal}} =
             signal(i, run, "approve", "b", %{signal_name: "rejected"})
  end

  test "a signal held for code that waits later reaches the first wait, on a later revision",
       %{i: i} do
    run = agent_run(i, "agent")
    work = running("agent")
    # Read now; the step's own progress makes this revision stale before it waits.
    stale = revision(i, run)

    held =
      Task.async(fn ->
        signal(i, run, "agent", "held", %{wait_ms: 10_000, expected_revision: stale})
      end)

    Process.sleep(100)
    send(work, :go)
    assert {:ok, %{accepted: true}} = Task.await(held, 10_000)
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed)
    assert hd(done.steps).output["reply"] =~ "held"

    # That wait is over: a signal naming it, or one on the old revision, cannot reopen it.
    assert {:error, %{code: :workflow_not_active}} =
             signal(i, run, "agent", "again", %{wait_key: "approval"})

    assert status(i, run, "agent") == :completed
  end

  test "a stale revision is not held once the code's wait for that signal closed", %{i: i} do
    definition =
      Loom.Workflow.new("twice", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("agent", "twice", "1")

    run = submit(i, definition, "twice")
    {:ok, _} = await_status(i, run, :waiting_signal)
    # Read while the first wait is open; it closes before this signal comes.
    seen = revision(i, run)
    assert {:ok, _} = signal(i, run, "agent", "first")
    work = running("twice")

    assert {:error, %{code: :stale_revision}} =
             signal(i, run, "agent", "for-first", %{wait_ms: 2_000, expected_revision: seen})

    # Naming the second wait, a signal on a revision read now is held until it opens.
    held =
      Task.async(fn ->
        signal(i, run, "agent", "second", %{wait_ms: 10_000, wait_key: "second"})
      end)

    Process.sleep(100)
    send(work, :go)
    assert {:ok, _} = Task.await(held, 10_000)
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed)
  end

  defp await_status(i, run, step_status, tries \\ 300) do
    case status(i, run, "agent") do
      ^step_status -> {:ok, step_status}
      _ when tries == 0 -> {:error, :timeout}
      _ -> Process.sleep(10) && await_status(i, run, step_status, tries - 1)
    end
  end
end
