# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomJournalPatchTest do
  # Code patch markers: a journaled step's code changes while runs are in flight.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # Old code: a, wait, b-old. New code: a, [x-new if patched], wait, b-new | b-old.
  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      code = :persistent_term.get(:loom_patch_code, :old)

      call = fn key ->
        {:ok, _} =
          Loom.Journal.step(options, key, :read_only, fn ->
            send(owner, {:called, envelope.workflow_id, key})
            {:ok, key}
          end)
      end

      call.("a")

      if code == :new and :persistent_term.get(:loom_patch_crash, false) do
        :persistent_term.erase(:loom_patch_crash)
        raise "crash before the marker"
      end

      patched = code == :new and Loom.Journal.patched(options, "dedupe")
      if patched, do: call.("x-new")
      {:ok, _} = Loom.Journal.wait(options, "hold", "go", 60_000)
      call.(if patched, do: "b-new", else: "b-old")
      send(owner, {:done, envelope.workflow_id, patched})
      Loom.Operation.result(envelope, :completed, %{"patched" => patched})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "patch"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  setup do
    on_exit(fn ->
      :persistent_term.erase(:loom_patch_code)
      :persistent_term.erase(:loom_patch_crash)
    end)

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

  defp submit(i, id) do
    d =
      Loom.Workflow.new("patched",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 4,
          max_attempts: 6,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("agent", "agent", "1")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, %{}))

    run
  end

  defp waiting(i, run) do
    Enum.find_value(1..400, fn _ ->
      {:ok, s} = Loom.get(i, @context, run)
      (hd(s.steps).status == :waiting_signal && s) || (Process.sleep(25) && nil)
    end) || flunk("the step did not wait")
  end

  defp go(i, run) do
    s = waiting(i, run)

    {:ok, _} =
      Loom.signal(i, @context, %{
        schema_version: 1,
        command_id: "go-#{System.unique_integer([:positive])}",
        workflow_id: run,
        expected_revision: s.revision,
        step_id: "agent",
        signal_name: "go",
        value: :null
      })
  end

  defp calls(run) do
    receive do
      {:called, ^run, key} -> [key | calls(run)]
    after
      300 -> []
    end
  end

  test "a run in flight on the old code keeps it after the new code is deployed", %{i: i} do
    :persistent_term.put(:loom_patch_code, :old)
    run = submit(i, "in-flight")
    waiting(i, run)
    assert calls(run) == ["a"]

    # Deploy: the run resumes on the new code, past the marker's point.
    :persistent_term.put(:loom_patch_code, :new)
    go(i, run)
    assert_receive {:done, ^run, false}, 5_000
    assert calls(run) == ["b-old"]
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"patched" => false}

    # A rewind on the new code is a new run of the step: it takes the patched code,
    # still reusing the recorded "a" and wait.
    {:ok, %{workflow_id: again}} =
      Loom.rewind(i, @context, %{
        schema_version: 1,
        command_id: "again",
        workflow_id: run,
        step_id: "agent"
      })

    assert_receive {:done, ^again, true}, 5_000
    assert calls(again) == ["x-new", "b-new"]
  end

  test "a new run takes the patched code, on every attempt", %{i: i} do
    :persistent_term.put(:loom_patch_code, :new)
    run = submit(i, "fresh")
    waiting(i, run)
    assert calls(run) == ["a", "x-new"]

    go(i, run)
    assert_receive {:done, ^run, true}, 5_000
    assert calls(run) == ["b-new"]
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)

    {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "agent")
    assert %{status: :completed, result: true} = Enum.find(entries, &(&1.key == "patch:dedupe"))
  end

  test "an attempt that crashed before the marker still takes the patched code", %{i: i} do
    :persistent_term.put(:loom_patch_code, :new)
    :persistent_term.put(:loom_patch_crash, true)
    run = submit(i, "crashed")
    waiting(i, run)
    # "a" ran once; the second attempt reused it and reached the marker.
    assert calls(run) == ["a", "x-new"]
    go(i, run)
    assert_receive {:done, ^run, true}, 5_000
  end
end
