# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomRewindTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # Reports each execution; step "b" fails while the run's "broken" flag is set.
  defmodule Work do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      name = envelope.input["step"]["name"]
      send(owner, {:ran, name})

      if (name == "b" and :persistent_term.get(:loom_rewind_broken, false)) or
           envelope.input["step"]["bad"] == true do
        # Late enough that the steps beside it have finished.
        Process.sleep(300)
        Loom.Operation.result(envelope, :failed, %{"reason" => "bug"}, retryable: false)
      else
        Loom.Operation.result(envelope, :completed, %{
          "step" => name,
          "deps" => envelope.input["dependencies"]
        })
      end
    end
  end

  # A journaled agent step: a billable plan call, then research on a topic the
  # test can change (a code fix), then the broken part.
  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      call = fn key ->
        send(owner, {:call, key})
        {:ok, %{"value" => key}}
      end

      topic = :persistent_term.get(:loom_rewind_topic, "a")

      with {:ok, _} <-
             Loom.Journal.step(options, "plan", :billable, %{"v" => 1}, fn -> call.("plan") end),
           {:ok, found} <-
             Loom.Journal.step(options, "research", :read_only, %{"topic" => topic}, fn ->
               call.("research")
             end) do
        if :persistent_term.get(:loom_rewind_broken, false),
          do: Loom.Operation.result(envelope, :failed, %{"reason" => "bug"}, retryable: false),
          else: Loom.Operation.result(envelope, :completed, found)
      end
    end
  end

  # A journaled agent mid-session: a billable plan call, then it waits for "go".
  defmodule Session do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      {:ok, plan} =
        Loom.Journal.step(options, "plan", :billable, %{"v" => 1}, fn ->
          send(owner, {:call, "plan"})
          {:ok, %{"plan" => 1}}
        end)

      {:ok, _} = Loom.Journal.wait(options, "go", "go", 60_000)
      Loom.Operation.result(envelope, :completed, plan)
    end
  end

  # Runs until the test sends :go to the process it reports.
  defmodule Block do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:blocked, self()})

      receive do
        :go -> Loom.Operation.result(envelope, :completed, %{"step" => "slow"})
      after
        10_000 -> Loom.Operation.result(envelope, :failed, %{"reason" => "never released"})
      end
    end
  end

  defmodule Unsure do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:ran, "unsure"})
      Loom.Operation.result(envelope, :uncertain, %{})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "rewind"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  setup do
    on_exit(fn ->
      :persistent_term.erase(:loom_rewind_broken)
      :persistent_term.erase(:loom_rewind_topic)
    end)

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
             effect: :billable,
             journaled: true
           },
           {"block", "1"} => %{module: Block, options: %{owner: self()}, effect: :read_only},
           {"session", "1"} => %{
             module: Session,
             options: %{owner: self()},
             effect: :billable,
             journaled: true
           },
           {"unsure", "1"} => %{
             module: Unsure,
             options: %{owner: self()},
             effect: :uncertain_mutation
           }
         }}
      )

    %{i: i}
  end

  defp definition(steps) do
    Enum.reduce(
      steps,
      Loom.Workflow.new("rewind",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 8,
          max_attempts: 8,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      ),
      fn
        {:gate, id, deps}, w ->
          Loom.Workflow.gate(w, id, "review", dependencies: deps)

        {:loop, id, deps}, w ->
          op = &%{operation: "work", operation_version: "1", input: %{"name" => &1}}

          Loom.Workflow.loop(w, id, op.("gen"), op.("ver"),
            max_iterations: 2,
            dependencies: deps
          )

        {:agent, id, deps}, w ->
          Loom.Workflow.operation(w, id, "agent", "1", dependencies: deps)

        {:unsure, id, deps}, w ->
          Loom.Workflow.operation(w, id, "unsure", "1", dependencies: deps)

        {:session, id, deps}, w ->
          Loom.Workflow.operation(w, id, "session", "1", dependencies: deps)

        {:block, id, deps}, w ->
          Loom.Workflow.operation(w, id, "block", "1", dependencies: deps)

        {id, deps}, w ->
          Loom.Workflow.operation(w, id, "work", "1", dependencies: deps, input: %{"name" => id})
      end
    )
  end

  defp rewind(i, id, command_id, step, extra \\ %{}),
    do:
      Loom.rewind(
        i,
        @context,
        Map.merge(
          %{schema_version: 1, command_id: command_id, workflow_id: id, step_id: step},
          extra
        )
      )

  defp calls do
    receive do
      {:call, key} -> [key | calls()]
    after
      200 -> []
    end
  end

  defp ran do
    receive do
      {:ran, name} -> [name | ran()]
    after
      200 -> []
    end
  end

  defp step(snapshot, id), do: Enum.find(snapshot.steps, &(&1.id == id))

  defp await_step(i, run, id, status, tries \\ 400) do
    {:ok, snapshot} = Loom.get(i, @context, run)

    cond do
      step(snapshot, id).status == status -> snapshot
      tries == 0 -> flunk("#{id} never reached #{status}")
      true -> Process.sleep(25) && await_step(i, run, id, status, tries - 1)
    end
  end

  test "a failed run rewound from the failed step reuses the steps before and beside it", %{
    i: i
  } do
    # a -> b -> c, and d after a, beside b.
    d = definition([{"a", []}, {"b", ["a"]}, {"c", ["b"]}, {"d", ["a"]}])
    :persistent_term.put(:loom_rewind_broken, true)

    {:ok, %{workflow_id: original}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "o", "o", %{"q" => 1}))

    {:ok, failed} = Loom.Testing.await_status(i, @context, original, :failed, timeout: 10_000)
    assert Enum.sort(ran()) == ["a", "b", "d"]
    assert step(failed, "c").status != :completed

    # The bug is fixed; only b and what follows it runs again.
    :persistent_term.put(:loom_rewind_broken, false)
    {:ok, reply} = rewind(i, original, "rw1", "b")
    assert reply.reused_steps == ["a", "d"] and reply.rerun_steps == ["b", "c"]

    {:ok, run} =
      Loom.Testing.await_status(i, @context, reply.workflow_id, :completed, timeout: 10_000)

    assert Enum.sort(ran()) == ["b", "c"]
    assert run.rewound_from == %{workflow_id: original, step_id: "b"}
    assert step(run, "a").reused and step(run, "d").reused
    refute Map.has_key?(step(run, "b"), :reused)
    assert step(run, "a").attempt_count == 0 and step(run, "b").attempt_count == 1
    # Reused outputs flow into the steps that run again.
    assert step(run, "a").output == step(failed, "a").output
    assert step(run, "b").output["deps"]["a"] == step(failed, "a").output
    assert step(run, "c").output["deps"]["b"]["step"] == "b"

    # The same command returns the same run; a different step under it conflicts.
    assert {:ok, %{workflow_id: same}} = rewind(i, original, "rw1", "b")
    assert same == reply.workflow_id
    assert {:error, %{code: :idempotency_conflict}} = rewind(i, original, "rw1", "c")

    # A completed run rewound from its first step runs everything again.
    {:ok, all} = rewind(i, reply.workflow_id, "rw2", "a")
    assert all.reused_steps == []

    {:ok, _} =
      Loom.Testing.await_status(i, @context, all.workflow_id, :completed, timeout: 10_000)

    assert Enum.sort(ran()) == ["a", "b", "c", "d"]

    assert {:error, %{code: :unknown_step}} = rewind(i, original, "rw3", "zz")

    assert {:error, %{code: :not_found}} = rewind(i, "wf-missing", "rw4", "a")
  end

  test "corrected step inputs rerun those steps with their dependents", %{i: i} do
    # a -> b -> c, and d after a, beside b; b was given a bad input.
    d =
      definition([{"a", []}, {"b", ["a"]}, {"c", ["b"]}, {"d", ["a"]}])
      |> Map.update!(:steps, fn steps ->
        Enum.map(steps, fn
          %{id: "b"} = s -> %{s | input: %{"name" => "b", "bad" => true}}
          s -> s
        end)
      end)

    {:ok, %{workflow_id: original}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "ci", "ci", %{}))

    {:ok, _} = Loom.Testing.await_status(i, @context, original, :failed, timeout: 10_000)
    assert Enum.sort(ran()) == ["a", "b", "d"]

    fixed = [%{step_id: "b", input: %{"name" => "b"}}]
    {:ok, reply} = rewind(i, original, "fix-b", "b", %{step_inputs: fixed})
    assert reply.reused_steps == ["a", "d"] and reply.rerun_steps == ["b", "c"]

    {:ok, run} =
      Loom.Testing.await_status(i, @context, reply.workflow_id, :completed, timeout: 10_000)

    assert Enum.sort(ran()) == ["b", "c"]

    assert run.rewound_from == %{
             workflow_id: original,
             step_id: "b",
             corrected_inputs: ["b"]
           }

    # A step outside the rewound part runs again when its input is corrected.
    {:ok, again} =
      rewind(i, run.workflow_id, "fix-d", "c", %{
        step_inputs: [%{step_id: "d", input: %{"name" => "d2"}}]
      })

    assert again.reused_steps == ["a", "b"] and Enum.sort(again.rerun_steps) == ["c", "d"]

    {:ok, rerun} =
      Loom.Testing.await_status(i, @context, again.workflow_id, :completed, timeout: 10_000)

    assert Enum.sort(ran()) == ["c", "d2"]
    assert step(rerun, "d").output["step"] == "d2"

    # The same command returns the same run; other corrections under it conflict.
    assert {:ok, %{workflow_id: same}} = rewind(i, original, "fix-b", "b", %{step_inputs: fixed})
    assert same == reply.workflow_id

    assert {:error, %{code: :idempotency_conflict}} =
             rewind(i, original, "fix-b", "b", %{
               step_inputs: [%{step_id: "b", input: %{"name" => "other"}}]
             })

    assert {:error, %{code: :unknown_step}} =
             rewind(i, original, "x1", "b", %{step_inputs: [%{step_id: "zz", input: %{}}]})

    assert {:error, %{code: :invalid_input}} =
             rewind(i, original, "x2", "b", %{step_inputs: fixed ++ fixed})
  end

  test "only steps that take an input can be corrected", %{i: i} do
    d = definition([{"a", []}, {:gate, "g", ["a"]}])
    :persistent_term.put(:loom_rewind_broken, false)

    {:ok, %{workflow_id: original}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "gi", "gi", %{}))

    {:ok, s} = Loom.Testing.await_status(i, @context, original, :waiting_for_approval)

    {:ok, _} =
      Loom.cancel(i, @context, %{
        schema_version: 1,
        command_id: "stop",
        workflow_id: original,
        expected_revision: s.revision,
        reason: "done"
      })

    {:ok, _} = Loom.Testing.await_status(i, @context, original, :cancelled, timeout: 10_000)

    assert {:error, %{code: :step_input_not_supported}} =
             rewind(i, original, "x3", "a", %{step_inputs: [%{step_id: "g", input: %{}}]})
  end

  test "a gate before a step that runs again asks again; an unfinished run is refused", %{i: i} do
    d = definition([{"a", []}, {:gate, "g", ["a"]}, {"c", ["g"]}])

    {:ok, %{workflow_id: original}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "g", "g", %{}))

    {:ok, waiting} =
      Loom.Testing.await_status(i, @context, original, :waiting_for_approval, timeout: 10_000)

    assert {:error, %{code: :run_not_finished}} = rewind(i, original, "gw0", "c")

    {:ok, _} =
      Loom.cancel(i, @context, Loom.Workflow.cancellation(waiting, "stop", "Not needed"))

    {:ok, _} = Loom.Testing.await_status(i, @context, original, :cancelled, timeout: 10_000)
    assert ran() == ["a"]

    {:ok, reply} = rewind(i, original, "gw1", "c")
    assert reply.reused_steps == ["a"] and reply.rerun_steps == ["g", "c"]

    {:ok, run} =
      Loom.Testing.await_status(i, @context, reply.workflow_id, :waiting_for_approval,
        timeout: 10_000
      )

    assert ran() == [] and step(run, "a").reused and step(run, "g").status == :waiting_gate
  end

  test "a run suspended on an uncertain effect cannot be rewound", %{i: i} do
    # Loom never finishes a run with an unsettled effect, so rewind cannot repeat
    # one silently: the run must be reconciled first.
    d = definition([{:unsure, "u", []}, {"x", []}])

    {:ok, %{workflow_id: original}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "u", "u", %{}))

    {:ok, _} = Loom.Testing.await_status(i, @context, original, :suspended, timeout: 10_000)
    assert {:error, %{code: :run_not_finished}} = rewind(i, original, "uw1", "x")
    # Nor forked while it is suspended.
    assert {:error, %{code: :run_not_finished}} =
             rewind(i, original, "uw2", "x", %{allow_active: true})
  end

  test "an active run forks from a step while the original goes on", %{i: i} do
    d = definition([{"a", []}, {:gate, "g", ["a"]}, {"c", ["g"]}])

    {:ok, %{workflow_id: original}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "fork", "fork", %{}))

    {:ok, _} =
      Loom.Testing.await_status(i, @context, original, :waiting_for_approval, timeout: 10_000)

    assert ran() == ["a"]
    before = System.os_time(:millisecond)

    # Two forks of the same run: one reuses "a", the other gives "a" another input.
    {:ok, reply} =
      Loom.fork(i, @context, %{
        schema_version: 1,
        command_id: "f1",
        workflow_id: original,
        step_id: "g"
      })

    assert reply.reused_steps == ["a"] and reply.rerun_steps == ["g", "c"]

    {:ok, other} =
      Loom.fork(i, @context, %{
        schema_version: 1,
        command_id: "f2",
        workflow_id: original,
        step_id: "a",
        step_inputs: [%{step_id: "a", input: %{"name" => "a2"}}]
      })

    assert other.reused_steps == [] and other.rerun_steps == ["a", "g", "c"]

    {:ok, fork} =
      Loom.Testing.await_status(i, @context, reply.workflow_id, :waiting_for_approval,
        timeout: 10_000
      )

    assert step(fork, "a").reused and step(fork, "g").status == :waiting_gate
    assert %{workflow_id: ^original, step_id: "g", forked_at_unix_ms: at} = fork.rewound_from
    assert at >= before

    {:ok, _} =
      Loom.Testing.await_status(i, @context, other.workflow_id, :waiting_for_approval,
        timeout: 10_000
      )

    assert ran() == ["a2"]

    # The original is where it was.
    {:ok, still} = Loom.get(i, @context, original)
    assert {still.status, still.rewound_from} == {:waiting_for_approval, :null}
  end

  test "a journaled step forked mid-session reuses its recorded calls", %{i: i} do
    d = definition([{:session, "agent", []}])

    {:ok, %{workflow_id: original}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "session", "session", %{}))

    await_step(i, original, "agent", :waiting_signal)
    assert calls() == ["plan"]

    {:ok, reply} =
      Loom.fork(i, @context, %{
        schema_version: 1,
        command_id: "s1",
        workflow_id: original,
        step_id: "agent"
      })

    await_step(i, reply.workflow_id, "agent", :waiting_signal)

    # The fork waits on its own, and its plan call was copied, not made again.
    assert calls() == []
    {:ok, %{entries: entries}} = Loom.journal(i, @context, reply.workflow_id, "agent")
    plan = Enum.find(entries, &(&1.key == "plan"))
    assert plan.rewound_from == original and plan.status == :completed
  end

  test "a step running outside the forked part refuses the fork", %{i: i} do
    d = definition([{:block, "slow", []}, {"x", []}])

    {:ok, %{workflow_id: original}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "busy", "busy", %{}))

    assert_receive {:blocked, slow}, 5_000
    await_step(i, original, "x", :completed)

    assert {:error, %{code: :step_still_running, steps: ["slow"]}} =
             Loom.fork(i, @context, %{
               schema_version: 1,
               command_id: "b1",
               workflow_id: original,
               step_id: "x"
             })

    # Forking from the running step itself runs it in both runs.
    {:ok, reply} =
      Loom.fork(i, @context, %{
        schema_version: 1,
        command_id: "b2",
        workflow_id: original,
        step_id: "slow"
      })

    assert reply.reused_steps == ["x"]
    assert_receive {:blocked, forked}, 5_000
    send(slow, :go)
    send(forked, :go)
    {:ok, _} = Loom.Testing.await_status(i, @context, original, :completed, timeout: 10_000)

    {:ok, _} =
      Loom.Testing.await_status(i, @context, reply.workflow_id, :completed, timeout: 10_000)
  end

  test "a held run with a loop can be read before its steps exist", %{i: i} do
    d = definition([{"a", []}, {:loop, "l", ["a"]}])

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "lh", "lh", %{}, delay_ms: 60_000))

    assert {:ok, %{status: :held, steps: steps}} = Loom.get(i, @context, run)
    assert Enum.all?(steps, &(&1.status == :waiting_dependencies))
    repair = Enum.find(steps, &(&1.id == "@loop/l/2/generate")).repair
    assert %{status: :waiting, repairs_used: 0} = repair
  end

  test "rewinding from a loop runs all its iterations again", %{i: i} do
    # The fixture's verify step never satisfies the loop, so the run fails in it.
    d = definition([{"a", []}, {:loop, "l", ["a"]}])

    {:ok, %{workflow_id: original}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "lp", "lp", %{}))

    {:ok, _} = Loom.Testing.await_status(i, @context, original, :failed, timeout: 10_000)
    assert Enum.sort(ran()) == ["a", "gen", "ver"]

    {:ok, reply} = rewind(i, original, "lw1", "l")
    assert reply.reused_steps == ["a"] and reply.rerun_steps == ["l"]

    {:ok, run} =
      Loom.Testing.await_status(i, @context, reply.workflow_id, :failed, timeout: 10_000)

    assert Enum.sort(ran()) == ["gen", "ver"]
    assert step(run, "a").reused

    assert Enum.all?(
             Enum.filter(run.steps, &Map.has_key?(&1, :loop)),
             &(not Map.has_key?(&1, :reused))
           )
  end

  test "rewinding from one iteration of a loop rewinds the whole loop", %{i: i} do
    d = definition([{"a", []}, {:loop, "l", ["a"]}])

    {:ok, %{workflow_id: original}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "li", "li", %{}))

    {:ok, done} = Loom.Testing.await_status(i, @context, original, :failed, timeout: 10_000)
    ran()
    # Snapshots list each iteration's steps; any of them names the loop.
    assert Enum.any?(done.steps, &(&1.id == "@loop/l/2/generate"))

    {:ok, reply} = rewind(i, original, "li1", "@loop/l/2/generate")
    assert reply.reused_steps == ["a"] and reply.rerun_steps == ["l"]
    {:ok, _} = Loom.Testing.await_status(i, @context, reply.workflow_id, :failed, timeout: 10_000)
    assert Enum.sort(ran()) == ["gen", "ver"]

    assert {:error, %{code: :unknown_step}} = rewind(i, original, "li2", "@loop/x/1/verify")
  end

  test "a rewound journaled step reuses its recorded calls unless their input changed", %{i: i} do
    d = definition([{:agent, "agent", []}])
    :persistent_term.put(:loom_rewind_broken, true)

    {:ok, %{workflow_id: original}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "j", "j", %{}))

    {:ok, _} = Loom.Testing.await_status(i, @context, original, :failed, timeout: 10_000)
    assert calls() == ["plan", "research"]

    # The fix also changes the research topic: plan is reused, research runs again.
    :persistent_term.put(:loom_rewind_broken, false)
    :persistent_term.put(:loom_rewind_topic, "b")
    {:ok, reply} = rewind(i, original, "jw1", "agent")

    {:ok, _} =
      Loom.Testing.await_status(i, @context, reply.workflow_id, :completed, timeout: 10_000)

    assert calls() == ["research"]

    {:ok, %{entries: entries}} = Loom.journal(i, @context, reply.workflow_id, "agent")
    by_key = Map.new(entries, &{&1.key, &1})
    assert by_key["plan"].rewound_from == original and by_key["plan"].reused_count == 1
    refute Map.has_key?(by_key["research"], :rewound_from)

    # `journal: :fresh` runs every call again.
    {:ok, fresh} = rewind(i, original, "jw2", "agent", %{journal: :fresh})

    {:ok, _} =
      Loom.Testing.await_status(i, @context, fresh.workflow_id, :completed, timeout: 10_000)

    assert calls() == ["plan", "research"]

    # The journal choice is part of the rewind's identity.
    assert {:error, %{code: :idempotency_conflict}} = rewind(i, original, "jw2", "agent")
  end
end
