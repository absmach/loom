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

    {:ok, _} =
      Loom.signal(i, @context, %{
        schema_version: 1,
        command_id: "go",
        workflow_id: child_id,
        expected_revision: child.revision,
        step_id: "hold",
        signal_name: "never",
        value: %{"released" => true}
      })

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed)
    assert hd(done.steps).output["child/1"]["output"] == %{"hold" => %{"released" => true}}

    assert [%{status: :yielded}, %{status: :completed}] =
             hd(done.steps).attempts |> Enum.sort_by(& &1.number)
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
