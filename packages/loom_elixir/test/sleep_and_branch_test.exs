# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomSleepAndBranchTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, %{actor: %{authority_ref: "grant"}}, _, _), do: :allow
    def authorize(_, _, _, _), do: :deny
  end

  defmodule Record do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:ran, envelope.input["step"]["name"], System.system_time(:millisecond)})
      Loom.Operation.result(envelope, :completed, %{"ran" => envelope.input["step"]["name"]})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "branch"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"fixture.record", "1"} => %{
             module: Record,
             options: %{owner: self()},
             effect: :read_only
           }
         }}
      )

    %{i: i}
  end

  defp base(name) do
    Loom.Workflow.new(name,
      definition_version: "1",
      policy_version: "1",
      limits: %{
        max_steps: 16,
        max_attempts: 1,
        max_duration_ms: 60_000,
        max_output_bytes: 4096,
        max_cost_microunits: 0
      }
    )
  end

  defp op(wf, id, deps, extra \\ []),
    do:
      Loom.Workflow.operation(
        wf,
        id,
        "fixture.record",
        "1",
        Keyword.merge([dependencies: deps, input: %{"name" => id}], extra)
      )

  defp submit(i, definition, id) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, %{}))

    run
  end

  defp step(snapshot, id), do: Enum.find(snapshot.steps, &(&1.id == id))

  # review waits for a signal; escalate runs on timeout, publish otherwise; done joins both.
  defp review_flow(timeout_ms) do
    base("review-flow")
    |> Loom.Workflow.wait("review", "reviewed", timeout_ms, [], on_timeout: :continue)
    |> op("escalate", ["review"], run_if: Loom.Workflow.run_if("review", ["timed_out"], true))
    |> op("publish", ["review"],
      run_if: Loom.Workflow.run_if("review", ["timed_out"], true, negate: true)
    )
    |> op("done", ["escalate", "publish"])
  end

  test "a sleep holds no worker and releases its dependents after the duration", %{i: i} do
    wf =
      base("sleepy")
      |> op("before", [])
      |> Loom.Workflow.sleep("pause", 80, dependencies: ["before"])
      |> op("after", ["pause"])

    run = submit(i, wf, "sleepy")

    {:ok, snapshot} = Loom.Testing.await_status(i, @context, run, :completed)
    assert_receive {:ran, "before", before}
    assert_receive {:ran, "after", later}
    assert later - before >= 80
    pause = step(snapshot, "pause")
    assert pause.status == :completed and pause.attempt_count == 0 and pause.duration_ms == 80
    assert is_integer(pause.sleep_deadline_unix_ms)
    assert is_integer(pause.output["woke_at_unix_ms"])
  end

  test "cancelling a sleeping run stops it before its dependents", %{i: i} do
    wf = base("long-sleep") |> Loom.Workflow.sleep("pause", 30_000) |> op("after", ["pause"])
    run = submit(i, wf, "long-sleep")
    {:ok, sleeping} = await_step(i, run, "pause", :sleeping)

    {:ok, _} =
      Loom.cancel(i, @context, Loom.Workflow.cancellation(sleeping, "stop", "Not needed"))

    {:ok, snapshot} = Loom.Testing.await_status(i, @context, run, :cancelled)
    assert step(snapshot, "pause").status == :cancelled
    refute_received {:ran, "after", _}
  end

  test "a wait timeout can be routed instead of failing the run", %{i: i} do
    run = submit(i, review_flow(40), "timed-out")
    {:ok, snapshot} = Loom.Testing.await_status(i, @context, run, :completed)

    assert step(snapshot, "review").output == %{"timed_out" => true}
    assert step(snapshot, "review").on_timeout == :continue
    assert step(snapshot, "escalate").status == :completed
    assert step(snapshot, "publish").status == :skipped
    assert step(snapshot, "publish").output == :null
    assert step(snapshot, "done").status == :completed
    assert_receive {:ran, "escalate", _}
    refute_received {:ran, "publish", _}

    {:ok, events} = Loom.events(i, @context, run)
    assert Enum.count(events.events, &(&1.type == "step_skipped")) == 1
  end

  test "a signal before the timeout takes the other branch", %{i: i} do
    run = submit(i, review_flow(30_000), "signalled")
    {:ok, waiting} = await_step(i, run, "review", :waiting_signal)

    {:ok, _} =
      Loom.signal(i, @context, %{
        schema_version: 1,
        command_id: "review-1",
        workflow_id: run,
        expected_revision: waiting.revision,
        step_id: "review",
        signal_name: "reviewed",
        value: %{"approved" => true}
      })

    {:ok, snapshot} = Loom.Testing.await_status(i, @context, run, :completed)
    assert step(snapshot, "escalate").status == :skipped
    assert step(snapshot, "publish").status == :completed
    assert step(snapshot, "done").status == :completed
  end

  test "the default wait timeout still fails the run", %{i: i} do
    wf = base("strict") |> Loom.Workflow.wait("review", "reviewed", 30) |> op("after", ["review"])
    run = submit(i, wf, "strict")
    {:ok, snapshot} = Loom.Testing.await_status(i, @context, run, :failed)
    assert step(snapshot, "review").status == :failed
  end

  test "conditions must name a direct dependency and one comparison", %{i: i} do
    bad = base("bad") |> op("a", []) |> op("b", [], run_if: Loom.Workflow.run_if("a", [], 1))
    command = Loom.Workflow.submission(bad, "bad", "bad", %{})
    assert {:error, %{reason: :condition_dependency_required}} = Loom.submit(i, @context, command)

    both =
      base("both")
      |> op("a", [])
      |> op("b", ["a"], run_if: %{step: "a", path: [], equals: 1, not_equals: 2})

    assert {:error, %{reason: :choose_one_comparison}} =
             Loom.submit(i, @context, Loom.Workflow.submission(both, "both", "both", %{}))
  end

  test "grouped conditions route on several fields of a dependency's output", %{i: i} do
    f = &Loom.EventTrigger.filter/3
    any = &Loom.EventTrigger.any_of/1
    all = &Loom.EventTrigger.all_of/1

    # classify outputs %{"ran" => "classify"}.
    wf =
      base("route")
      |> op("classify", [])
      |> op("refund", ["classify"],
        run_if:
          Loom.Workflow.run_if(
            "classify",
            any.([f.(["ran"], "nope", []), f.(["ran"], "class", op: :starts_with)])
          )
      )
      |> op("escalate", ["classify"],
        run_if:
          Loom.Workflow.run_if(
            "classify",
            any.([
              f.(["ran"], "x", []),
              all.([f.(["ran"], "class", op: :starts_with), f.(["ran"], "zzz", [])])
            ])
          )
      )
      |> op("nested", ["classify"],
        run_if:
          Loom.Workflow.run_if(
            "classify",
            all.([
              any.([f.(["ran"], ["a", "classify"], op: :in)]),
              f.(["ran"], true, op: :exists)
            ])
          )
      )

    {:ok, snapshot} = Loom.Testing.await_status(i, @context, submit(i, wf, "route"), :completed)
    assert step(snapshot, "refund").status == :completed
    assert step(snapshot, "escalate").status == :skipped
    assert step(snapshot, "nested").status == :completed
  end

  test "groups need 1..8 members, at most 4 levels and 32 conditions", %{i: i} do
    leaf = %{path: ["ran"], equals: 1}

    reason = fn run_if ->
      wf = base("g") |> op("a", []) |> op("b", ["a"], run_if: Map.put(run_if, :step, "a"))

      case Loom.submit(i, @context, Loom.Workflow.submission(wf, "g", "g", %{})) do
        {:error, %{reason: reason}} -> reason
        other -> other
      end
    end

    deep = Enum.reduce(1..4, leaf, fn _, c -> %{any_of: [c]} end)
    assert reason.(deep) == :group_too_deep
    wide = %{any_of: List.duplicate(%{all_of: List.duplicate(leaf, 8)}, 5)}
    assert reason.(wide) == :too_many_conditions
    assert reason.(%{any_of: [leaf], path: ["x"]}) == :unknown_field
    assert reason.(%{any_of: [leaf], all_of: [leaf]}) == :choose_one_comparison
    assert reason.(%{any_of: [%{path: ["x"], equals: 1, gt: 0}]}) == :choose_one_comparison
    refute reason.(%{any_of: []}) in [nil, :ok]
  end

  defp await_step(i, run, id, status, tries \\ 300) do
    {:ok, snapshot} = Loom.get(i, @context, run)

    cond do
      step(snapshot, id).status == status -> {:ok, snapshot}
      tries == 0 -> {:error, step(snapshot, id).status}
      true -> Process.sleep(10) && await_step(i, run, id, status, tries - 1)
    end
  end
end
