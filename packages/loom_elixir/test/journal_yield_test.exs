# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomJournalYieldTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, %{actor: %{authority_ref: "grant"}}, _, _), do: :allow
    def authorize(_, _, _, _), do: :deny
  end

  # Journaled code that sleeps or waits between two recorded calls.
  defmodule Pausing do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      call = fn key ->
        send(owner, {:call, key, envelope.generation, System.system_time(:millisecond)})
        {:ok, %{"done" => key}}
      end

      {:ok, _} = Loom.Journal.step(options, "before", :read_only, fn -> call.("before") end)

      paused =
        case envelope.input["workflow"]["mode"] do
          "sleep" ->
            Loom.Journal.sleep(options, "nap", 80)

          "wait" ->
            Loom.Journal.wait(
              options,
              "approval",
              "approved",
              envelope.input["workflow"]["timeout"]
            )
        end

      {:ok, _} = Loom.Journal.step(options, "after", :read_only, fn -> call.("after") end)
      Loom.Operation.result(envelope, :completed, %{"paused" => inspect(paused)})
    end
  end

  defmodule Plain do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      reply = Loom.Journal.sleep(options, "nap", 10)
      Loom.Operation.result(envelope, :completed, %{"reply" => inspect(reply)})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "yield"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  setup do
    pausing = %{module: Pausing, options: %{owner: self()}, effect: :read_only, journaled: true}

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"agent.pause", "1"} => pausing,
           {"plain.op", "1"} => %{module: Plain, options: %{}, effect: :read_only}
         }}
      )

    %{i: i}
  end

  # max_attempts 1: yields must not consume the attempt limit.
  defp submit(i, id, input, operation \\ "agent.pause") do
    definition =
      Loom.Workflow.new("pausing",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 4,
          max_attempts: 1,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("agent", operation, "1")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, input))

    run
  end

  defp step(snapshot), do: hd(snapshot.steps)

  defp await_step(i, run, status, tries \\ 300) do
    {:ok, snapshot} = Loom.get(i, @context, run)

    cond do
      step(snapshot).status == status -> {:ok, snapshot}
      tries == 0 -> {:error, step(snapshot).status}
      true -> Process.sleep(10) && await_step(i, run, status, tries - 1)
    end
  end

  defp attempts(snapshot), do: step(snapshot).attempts |> Enum.sort_by(& &1.number)

  test "a sleep in code ends the attempt and a new attempt resumes after it", %{i: i} do
    run = submit(i, "sleep", %{"mode" => "sleep"})
    {:ok, sleeping} = await_step(i, run, :sleeping)
    assert %{kind: :sleep, key: "nap", deadline_unix_ms: due} = step(sleeping).yield
    assert is_integer(due)

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed)
    assert_received {:call, "before", 1, before}
    assert_received {:call, "after", 2, later}
    refute_received {:call, "before", 2, _}
    assert later - before >= 80

    assert [%{status: :yielded, number: 1}, %{status: :completed, number: 2}] = attempts(done)
    assert step(done).output["paused"] == ":ok"

    {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "agent")
    assert %{kind: :sleep, status: :completed} = Enum.find(entries, &(&1.key == "nap"))
    assert %{reused_count: 1} = Enum.find(entries, &(&1.key == "before"))
  end

  test "a wait in code resumes with the signal's value", %{i: i} do
    run = submit(i, "wait", %{"mode" => "wait", "timeout" => 30_000})
    {:ok, waiting} = await_step(i, run, :waiting_signal)
    assert %{kind: :wait, signal_name: "approved"} = step(waiting).yield

    signal = fn name, id, revision ->
      Loom.signal(i, @context, %{
        schema_version: 1,
        command_id: id,
        workflow_id: run,
        expected_revision: revision,
        step_id: "agent",
        signal_name: name,
        value: %{"approved_by" => "reviewer"}
      })
    end

    assert {:error, %{code: :signal_not_waiting}} = signal.("other", "wrong", waiting.revision)
    assert {:ok, _} = signal.("approved", "right", waiting.revision)

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed)
    assert step(done).output["paused"] =~ "approved_by"
    assert [%{status: :yielded}, %{status: :completed}] = attempts(done)
  end

  test "a wait in code that times out returns :timeout to the code", %{i: i} do
    run = submit(i, "timeout", %{"mode" => "wait", "timeout" => 50})
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed)
    assert step(done).output["paused"] == ":timeout"

    {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "agent")
    assert %{kind: :wait, wait_outcome: :timed_out} = Enum.find(entries, &(&1.key == "approval"))
  end

  test "an operation that is not journaled cannot pause", %{i: i} do
    run = submit(i, "plain", %{}, "plain.op")
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed)
    assert step(done).output["reply"] =~ "journal_not_enabled"
  end
end
