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

      if name == "b" and :persistent_term.get(:loom_rewind_broken, false) do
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
