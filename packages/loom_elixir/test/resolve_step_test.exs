# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomResolveStepTest do
  # An operator completes or skips a stuck step; its dependents proceed.
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(:resolve_step, _, %{command: %{reason: "denied"}}, _), do: :deny
    def authorize(_, _, _, _), do: :allow
  end

  # Reports its dependencies' outputs; "block" waits for the test.
  defmodule Work do
    def execute(envelope, %{owner: owner}) do
      send(owner, {:ran, envelope.input["step"]["name"], envelope.input["dependencies"], self()})
      if envelope.input["step"]["name"] == "block", do: receive(do: (:go -> :ok))
      Loom.Operation.result(envelope, :completed, %{"done" => true}, receipt_ref: "r")
    end
  end

  defmodule Agent do
    def execute(envelope, %{owner: owner} = options) do
      send(owner, {:agent, envelope.attempt_id})
      {:ok, _} = Loom.Journal.wait(options, "approval", "approved", 600_000)
      Loom.Operation.result(envelope, :completed, %{"from" => "agent"})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "resolve"},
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
           {"work", "1"} => %{module: Work, options: %{owner: self()}, effect: :read_only},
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

  defp after_step(d, id, dep),
    do: Loom.Workflow.operation(d, id, "work", "1", input: %{"name" => id}, dependencies: [dep])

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
      step(i, run, id).status == status || (Process.sleep(25) && nil)
    end) || flunk("#{id} never became #{status}")
  end

  defp resolve(i, run, step, outcome, extra \\ %{}) do
    Loom.resolve_step(
      i,
      @context,
      Map.merge(
        %{
          command_id: "resolve-#{System.unique_integer([:positive])}",
          workflow_id: run,
          step_id: step,
          outcome: outcome,
          reason: "operator decision"
        },
        extra
      )
    )
  end

  test "a stuck wait is completed with an output its dependent receives", %{i: i} do
    d =
      new("stuck-wait")
      |> Loom.Workflow.wait("hold", "never", 600_000)
      |> after_step("next", "hold")

    run = submit(i, d, "wait")
    waiting(i, run, "hold", :waiting_signal)

    assert {:ok, %{accepted: true}} = resolve(i, run, "hold", :completed, %{output: %{"ok" => 1}})
    assert_receive {:ran, "next", %{"hold" => %{"ok" => 1}}, _}, 5_000
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert Enum.find(done.steps, &(&1.id == "hold")).output == %{"ok" => 1}

    {:ok, %{events: events}} = Loom.events(i, @context, run)
    assert Enum.any?(events, &(&1.type == "workflow_step_resolved"))
  end

  test "a long sleep is skipped and its dependent runs with a null output from it", %{i: i} do
    d = new("stuck-sleep") |> Loom.Workflow.sleep("nap", 3_000_000) |> after_step("next", "nap")
    run = submit(i, d, "sleep")
    waiting(i, run, "nap", :sleeping)

    assert {:ok, _} = resolve(i, run, "nap", :skipped)
    assert_receive {:ran, "next", deps, _}, 5_000
    # As for a run_if skip: settled, with no output.
    assert deps["nap"] == :null
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert Enum.find(done.steps, &(&1.id == "nap")).status == :skipped
  end

  test "a journaled step yielded at a wait is completed without running again", %{i: i} do
    d =
      new("stuck-agent")
      |> Loom.Workflow.operation("agent", "agent", "1")
      |> after_step("next", "agent")

    run = submit(i, d, "agent")
    assert_receive {:agent, _}, 5_000
    waiting(i, run, "agent", :waiting_signal)

    assert {:ok, _} = resolve(i, run, "agent", :completed, %{output: %{"manual" => true}})
    assert_receive {:ran, "next", %{"agent" => %{"manual" => true}}, _}, 5_000
    refute_receive {:agent, _}, 300
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
  end

  test "a resolve in a paused run waits for the unpause to go on", %{i: i} do
    d =
      new("paused") |> Loom.Workflow.wait("hold", "never", 600_000) |> after_step("next", "hold")

    run = submit(i, d, "paused")
    waiting(i, run, "hold", :waiting_signal)

    {:ok, _} =
      Loom.pause(i, @context, %{
        schema_version: 1,
        command_id: "p",
        workflow_id: run,
        reason: "look"
      })

    assert {:ok, _} = resolve(i, run, "hold", :completed, %{output: 1})
    refute_receive {:ran, "next", _, _}, 500

    {:ok, _} =
      Loom.unpause(i, @context, %{
        schema_version: 1,
        command_id: "u",
        workflow_id: run,
        reason: "go"
      })

    assert_receive {:ran, "next", %{"hold" => 1}, _}, 5_000
  end

  test "only a waiting step can be resolved, by an authorized operator", %{i: i} do
    d =
      new("refusals")
      |> Loom.Workflow.operation("block", "work", "1", input: %{"name" => "block"})
      |> Loom.Workflow.wait("hold", "never", 600_000)

    run = submit(i, d, "refusals")
    assert_receive {:ran, "block", _, worker}, 5_000
    waiting(i, run, "hold", :waiting_signal)

    assert {:error, %{code: :step_not_resolvable}} = resolve(i, run, "block", :completed)
    assert {:error, %{code: :unknown_step}} = resolve(i, run, "nope", :skipped)

    assert {:error, %{code: :output_limit_exceeded}} =
             resolve(i, run, "hold", :completed, %{output: String.duplicate("x", 300)})

    assert {:error, %{code: :invalid_input}} = resolve(i, run, "hold", :skipped, %{reason: " "})
    assert {:error, %{code: :forbidden}} = resolve(i, run, "hold", :skipped, %{reason: "denied"})

    # The same command is answered again; once resolved, the step is not waiting.
    command = %{command_id: "once"}
    assert {:ok, receipt} = resolve(i, run, "hold", :skipped, command)
    assert {:ok, ^receipt} = resolve(i, run, "hold", :skipped, command)
    assert {:error, %{code: :step_not_resolvable}} = resolve(i, run, "hold", :skipped)

    send(worker, :go)
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert {:error, %{code: :workflow_not_active}} = resolve(i, run, "hold", :skipped)
  end

  # The task process of `run`'s step in `status`.
  defp task_in(run, status) do
    Enum.find(Process.list(), fn pid ->
      match?({:loom_task, :init, 1}, :proc_lib.translate_initial_call(pid)) and
        match?({^status, %{task: task}} when elem(task, 2) == run, :sys.get_state(pid, 1_000))
    end)
  end

  # The run moved on (another step committed) while the resolve was committing:
  # the step answers stale_revision like any command, and is resolved again.
  test "a resolve racing another step's commit is retried, never answered as a bare error",
       %{i: i} do
    d =
      new("race")
      |> Loom.Workflow.wait("w", "go", 600_000)
      |> Loom.Workflow.sleep("s", 600)

    run = submit(i, d, "race")
    waiting(i, run, "w", :waiting_signal)
    task = task_in(run, :waiting_signal) || flunk("no waiting task")

    :ok = :sys.suspend(task)

    resolving =
      Task.async(fn -> resolve(i, run, "w", :completed, %{output: %{"by" => "hand"}}) end)

    Process.sleep(200)
    waiting(i, run, "s", :completed)
    :ok = :sys.resume(task)

    assert {:ok, _} = Task.await(resolving, 10_000)
    assert step(i, run, "w").output == %{"by" => "hand"}
  end
end
