# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomJournalSpawnTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, %{actor: %{authority_ref: "grant"}}, _, _), do: :allow
    def authorize(_, _, _, _), do: :deny
  end

  # Fans out to one child per item, then joins them.
  defmodule Fanout do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      items = envelope.input["workflow"]["items"]
      name = envelope.input["workflow"]["child"] || "summarize"

      spawned =
        for n <- items do
          Loom.Journal.spawn(options, "child/#{n}", name, %{"n" => n})
        end

      case Enum.find(spawned, &match?({:error, _}, &1)) do
        {:error, error} ->
          Loom.Operation.result(envelope, :failed, %{"spawn" => inspect(error)})

        nil ->
          {:ok, results} = Loom.Journal.join(options, "all", Enum.map(items, &"child/#{&1}"))
          Loom.Operation.result(envelope, :completed, results)
      end
    end
  end

  # Starts a detached run (and, in "wait" mode, an ordinary child too), then waits,
  # fails, or reports what a second spawn and a join of it return.
  defmodule Detacher do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      mode = envelope.input["workflow"]["mode"]

      {:ok, bg} =
        Loom.Journal.spawn(options, "bg", "blocked", %{"from" => "parent"}, detached: true)

      case mode do
        "wait" ->
          {:ok, fg} = Loom.Journal.spawn(options, "fg", "blocked", %{})
          send(:persistent_term.get(:loom_detach_owner), {:spawned, bg, fg})
          {:ok, _} = Loom.Journal.wait(options, "hold", "never", 60_000)
          Loom.Operation.result(envelope, :completed, %{})

        "fail" ->
          Loom.Operation.result(envelope, :failed, %{"detached" => bg.workflow_id},
            retryable: false
          )

        "join" ->
          {:ok, again} =
            Loom.Journal.spawn(options, "bg", "blocked", %{"from" => "parent"}, detached: true)

          joined = Loom.Journal.join(options, "all", ["bg"])
          over = Loom.Journal.spawn(options, "more", "blocked", %{}, detached: true)

          Loom.Operation.result(envelope, :completed, %{
            "same" => again == bg,
            "join" => inspect(joined),
            "over" => inspect(over),
            "detached" => bg.workflow_id
          })
      end
    end
  end

  defmodule Child do
    @behaviour Loom.Operation
    def execute(envelope, _) do
      n = envelope.input["workflow"]["n"]
      outcome = if n == 2 and envelope.input["step"]["fail_two"], do: :failed, else: :completed
      Loom.Operation.result(envelope, outcome, %{"echo" => n})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "spawn"},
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
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"agent.fanout", "1"} => %{
             module: Fanout,
             options: %{},
             effect: :read_only,
             journaled: true
           },
           {"agent.plain", "1"} => %{module: Fanout, options: %{}, effect: :read_only},
           {"agent.detach", "1"} => %{
             module: Detacher,
             options: %{},
             effect: :read_only,
             journaled: true
           },
           {"fixture.child", "1"} => %{module: Child, options: %{}, effect: :read_only}
         }}
      )

    %{i: i}
  end

  defp child(fail_two \\ false) do
    Loom.Workflow.new("summarize", definition_version: "1", policy_version: "1", limits: @limits)
    |> Loom.Workflow.operation("summarize", "fixture.child", "1",
      input: %{"fail_two" => fail_two}
    )
  end

  defp waiting_child do
    Loom.Workflow.new("blocked", definition_version: "1", policy_version: "1", limits: @limits)
    |> Loom.Workflow.wait("hold", "never", 60_000)
  end

  defp parent(definitions, operation \\ "agent.fanout", max \\ 3) do
    Loom.Workflow.new("fanout", definition_version: "1", policy_version: "1", limits: @limits)
    |> Loom.Workflow.operation("fanout", operation, "1",
      spawn: %{max_children: max, definitions: definitions}
    )
  end

  defp submit(i, definition, id, input) do
    Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, input))
  end

  test "a step fans out to runtime children and joins their outputs", %{i: i} do
    {:ok, %{workflow_id: run}} =
      submit(i, parent([%{name: "summarize", definition: child()}]), "fan", %{
        "items" => [1, 2, 3]
      })

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed)
    output = hd(done.steps).output

    for n <- 1..3 do
      assert %{
               "status" => "completed",
               "output" => %{"summarize" => %{"echo" => ^n}},
               "workflow_id" => id
             } =
               output["child/#{n}"]

      assert {:ok, %{status: :completed}} = Loom.get(i, @context, id)
    end

    # Fast children may finish before the join; it then completes without yielding.
    assert List.last(hd(done.steps).attempts |> Enum.sort_by(& &1.number)).status == :completed

    {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "fanout")
    assert Enum.count(entries, &(&1.kind == :spawn)) == 3
    assert %{kind: :join, status: :completed} = Enum.find(entries, &(&1.key == "all"))
  end

  test "a failed child is reported by the join instead of failing the parent", %{i: i} do
    {:ok, %{workflow_id: run}} =
      submit(i, parent([%{name: "summarize", definition: child(true)}]), "partial", %{
        "items" => [1, 2]
      })

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed)
    assert hd(done.steps).output["child/1"]["status"] == "completed"
    assert hd(done.steps).output["child/2"]["status"] == "failed"
  end

  test "undeclared names and the per-step child limit are refused", %{i: i} do
    definitions = [%{name: "summarize", definition: child()}]

    {:ok, %{workflow_id: undeclared}} =
      submit(i, parent(definitions), "undeclared", %{"items" => [1], "child" => "other"})

    {:ok, done} = Loom.Testing.await_status(i, @context, undeclared, :failed)
    assert hd(done.steps).output["spawn"] =~ "spawn_not_declared"

    {:ok, %{workflow_id: over}} =
      submit(i, parent(definitions, "agent.fanout", 2), "over", %{"items" => [1, 2, 3]})

    {:ok, done} = Loom.Testing.await_status(i, @context, over, :failed)
    assert hd(done.steps).output["spawn"] =~ "spawn_limit_reached"

    # A refusal is not recorded; replaying the code gives the same one.
    for run <- [undeclared, over] do
      {:ok, report} = Loom.Testing.replay(i, @context, run, hd(done.steps).id, Fanout)
      assert %{status: :ok, completed: true, divergences: []} = report
      {:ok, recorded} = Loom.get(i, @context, run)
      assert report.result.output == hd(recorded.steps).output
    end

    # A spawn within the limit that the recording lacks is still a change.
    defmodule Renamed do
      def execute(_, options), do: Loom.Journal.spawn(options, "new", "summarize", %{"n" => 1})
    end

    {:ok, report} = Loom.Testing.replay(i, @context, over, hd(done.steps).id, Renamed)
    assert %{status: :diverged, divergences: [%{key: "new", reason: :not_recorded}]} = report
  end

  test "cancelling a parent waiting on its children cancels them", %{i: i} do
    {:ok, %{workflow_id: run}} =
      submit(i, parent([%{name: "blocked", definition: waiting_child()}]), "cancel", %{
        "items" => [1],
        "child" => "blocked"
      })

    {:ok, waiting} = await_step(i, run, :waiting_children)
    {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "fanout")
    child_id = Enum.find(entries, &(&1.kind == :spawn)).result.workflow_id
    {:ok, _} = Loom.cancel(i, @context, Loom.Workflow.cancellation(waiting, "stop", "Not needed"))
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :cancelled)
    {:ok, _} = Loom.Testing.await_status(i, @context, child_id, :cancelled)
  end

  # A child a capacity limit holds has nothing running, but could still be resumed.
  test "cancelling a parent cancels a child suspended by a limit", %{i: i} do
    held =
      waiting_child()
      |> Map.put(:admission_policy, :suspend)
      |> Loom.Workflow.operation("after", "fixture.child", "1", dependencies: ["hold"])

    {:ok, %{workflow_id: run}} =
      submit(i, parent([%{name: "blocked", definition: held}]), "cancel-held", %{
        "items" => [1],
        "child" => "blocked"
      })

    {:ok, _} = await_step(i, run, :waiting_children)
    {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "fanout")
    child_id = Enum.find(entries, &(&1.kind == :spawn)).result.workflow_id
    {:ok, child} = await_step(i, child_id, :waiting_signal)
    admit_nothing(i)
    release(i, child, "hold")
    {:ok, _} = Loom.Testing.await_status(i, @context, child_id, :suspended)
    {:ok, waiting} = Loom.get(i, @context, run)
    {:ok, _} = Loom.cancel(i, @context, Loom.Workflow.cancellation(waiting, "stop", "Not needed"))
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :cancelled)
    {:ok, _} = Loom.Testing.await_status(i, @context, child_id, :cancelled)
  end

  # A suspended parent keeps its children, as it may resume: they go with it when
  # it is cancelled instead.
  test "cancelling a suspended parent cancels its children", %{i: i} do
    :persistent_term.put(:loom_detach_owner, self())
    on_exit(fn -> :persistent_term.erase(:loom_detach_owner) end)
    d = Map.put(detacher(), :admission_policy, :suspend)
    d = %{d | limits: %{d.limits | max_duration_ms: 60_000}}
    {:ok, %{workflow_id: run}} = submit(i, d, "suspended-parent", %{"mode" => "wait"})
    assert_receive {:spawned, %{workflow_id: bg}, %{workflow_id: fg}}, 5_000
    {:ok, waiting} = await_step(i, run, :waiting_signal)
    {:ok, _} = Loom.Testing.await_status(i, @context, fg, :running)
    admit_nothing(i)
    release(i, waiting, "fanout")
    {:ok, held} = Loom.Testing.await_status(i, @context, run, :suspended)
    assert {:ok, %{status: :running}} = Loom.get(i, @context, fg)
    {:ok, _} = Loom.cancel(i, @context, Loom.Workflow.cancellation(held, "stop", "Not needed"))
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :cancelled)
    {:ok, _} = Loom.Testing.await_status(i, @context, fg, :cancelled)
    assert {:ok, %{status: :running}} = Loom.get(i, @context, bg)
  end

  defp admit_nothing(i) do
    {:ok, limit} = Loom.outstanding_capacity(i, @context)

    {:ok, _} =
      Loom.set_outstanding_capacity(i, @context, %{
        schema_version: 1,
        command_id: "none",
        expected_revision: limit.revision,
        max_outstanding: 0,
        reason: "hold"
      })
  end

  defp release(i, run, step) do
    {:ok, _} =
      Loom.signal(i, @context, %{
        schema_version: 1,
        command_id: "release",
        workflow_id: run.workflow_id,
        expected_revision: run.revision,
        step_id: step,
        signal_name: "never",
        value: %{}
      })
  end

  test "a join waits without a worker and resumes when its children finish", %{i: i} do
    {:ok, %{workflow_id: run}} =
      submit(i, parent([%{name: "blocked", definition: waiting_child()}]), "resume", %{
        "items" => [1],
        "child" => "blocked"
      })

    {:ok, waiting} = await_step(i, run, :waiting_children)
    assert %{kind: :join, key: "all"} = hd(waiting.steps).yield
    {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "fanout")
    child_id = Enum.find(entries, &(&1.kind == :spawn)).result.workflow_id
    {:ok, child} = Loom.Testing.await_status(i, @context, child_id, :running)

    # Running is not yet waiting: the signal is held until the step waits.
    {:ok, _} =
      Loom.signal(i, @context, %{
        schema_version: 1,
        command_id: "go",
        workflow_id: child_id,
        expected_revision: child.revision,
        step_id: "hold",
        signal_name: "never",
        value: %{"released" => true},
        wait_ms: 10_000
      })

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed)
    assert hd(done.steps).output["child/1"]["output"] == %{"hold" => %{"released" => true}}

    assert [%{status: :yielded}, %{status: :completed}] =
             hd(done.steps).attempts |> Enum.sort_by(& &1.number)
  end

  # The parent has 5 s; its spawned definition 60 s.
  defp detacher(max \\ 3) do
    d = parent([%{name: "blocked", definition: waiting_child()}], "agent.detach", max)
    %{d | limits: %{d.limits | max_duration_ms: 5_000}}
  end

  test "a detached run outlives a cancelled parent; an ordinary child does not", %{i: i} do
    :persistent_term.put(:loom_detach_owner, self())
    on_exit(fn -> :persistent_term.erase(:loom_detach_owner) end)
    {:ok, %{workflow_id: run}} = submit(i, detacher(), "detach-wait", %{"mode" => "wait"})
    assert_receive {:spawned, %{workflow_id: bg}, %{workflow_id: fg}}, 5_000

    # The step yields into its wait; cancel once it is there, at that revision.
    waiting =
      Enum.find_value(1..400, fn _ ->
        {:ok, s} = Loom.get(i, @context, run)
        (hd(s.steps).status == :waiting_signal && s) || (Process.sleep(25) && nil)
      end)

    {:ok, _} = Loom.cancel(i, @context, Loom.Workflow.cancellation(waiting, "stop", "done"))
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :cancelled, timeout: 10_000)
    {:ok, _} = Loom.Testing.await_status(i, @context, fg, :cancelled, timeout: 10_000)

    Process.sleep(200)
    {:ok, detached} = Loom.get(i, @context, bg)
    assert detached.status == :running
    assert detached.started_by == %{workflow_id: run, step_id: "fanout", key: "bg"}
    assert detached.name == "blocked"
    {:ok, child} = Loom.get(i, @context, fg)
    assert child.started_by == :null

    # Its own deadline; an ordinary child is held to the parent's.
    assert detached.deadline_unix_ms - detached.created_at_unix_ms == 60_000
    {:ok, parent} = Loom.get(i, @context, run)
    assert child.deadline_unix_ms <= parent.deadline_unix_ms

    {:ok, %{workflows: listed}} = Loom.list(i, @context, status: :running)
    assert bg in Enum.map(listed, & &1.workflow_id)
  end

  test "a detached run outlives a failed parent", %{i: i} do
    {:ok, %{workflow_id: run}} = submit(i, detacher(), "detach-fail", %{"mode" => "fail"})
    {:ok, failed} = Loom.Testing.await_status(i, @context, run, :failed, timeout: 10_000)
    bg = hd(failed.steps).output["detached"]
    Process.sleep(200)
    assert {:ok, %{status: :running}} = Loom.get(i, @context, bg)
  end

  test "a detached run is started once, cannot be joined, and counts as a child", %{i: i} do
    {:ok, %{workflow_id: run}} = submit(i, detacher(1), "detach-join", %{"mode" => "join"})
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    output = hd(done.steps).output
    assert output["same"] == true
    assert output["join"] =~ "join_unknown_child"
    assert output["over"] =~ "spawn_limit_reached"
    assert {:ok, %{status: :running}} = Loom.get(i, @context, output["detached"])
  end

  test "spawn needs a journaled operation", %{i: i} do
    assert {:error, %{reason: :spawn_requires_journal}} =
             submit(
               i,
               parent([%{name: "summarize", definition: child()}], "agent.plain"),
               "plain",
               %{}
             )
  end

  defp await_step(i, run, status, tries \\ 300) do
    {:ok, snapshot} = Loom.get(i, @context, run)

    cond do
      hd(snapshot.steps).status == status -> {:ok, snapshot}
      tries == 0 -> {:error, hd(snapshot.steps).status}
      true -> Process.sleep(10) && await_step(i, run, status, tries - 1)
    end
  end
end
