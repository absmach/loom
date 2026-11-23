defmodule LoomMapTest do
  # Declarative fan-out: a map step starts one child run per item of a list in a
  # dependency's output and joins them in order.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Echo do
    @behaviour Loom.Operation
    def execute(envelope, _),
      do: Loom.Operation.result(envelope, :completed, envelope.input["workflow"])
  end

  # Fails for the item "bad"; otherwise returns the item upcased.
  defmodule Check do
    @behaviour Loom.Operation
    def execute(%{input: %{"workflow" => %{"item" => "bad"}}} = envelope, _),
      do: Loom.Operation.result(envelope, :failed, %{"reason" => "bad item"})

    def execute(%{input: %{"workflow" => input}} = envelope, _),
      do:
        Loom.Operation.result(
          envelope,
          :completed,
          Map.merge(Map.take(input, ["style"]), %{
            "up" => String.upcase(input["item"]),
            "index" => input["index"]
          })
        )
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "map"},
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
           {"fixture.echo", "1"} => %{module: Echo, options: %{}, effect: :read_only},
           {"fixture.check", "1"} => %{module: Check, options: %{}, effect: :read_only}
         }}
      )

    %{i: i}
  end

  defp new(name),
    do: Loom.Workflow.new(name, definition_version: "1", policy_version: "1", limits: @limits)

  # A child that checks its item and completes, or waits for "go" first when `hold`.
  defp child(hold \\ false) do
    c = new("map-child") |> Loom.Workflow.operation("check", "fixture.check", "1")
    if hold, do: Loom.Workflow.wait(c, "hold", "go", 60_000, ["check"]), else: c
  end

  defp parent(child, options \\ []) do
    new("map-parent")
    |> Loom.Workflow.operation("source", "fixture.echo", "1")
    |> Loom.Workflow.map("fan", child, {"source", ["docs"]}, [max_items: 4] ++ options)
  end

  defp run!(i, definition, id, input) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, input))

    run
  end

  defp await(i, run, status),
    do: Loom.Testing.await_status(i, @context, run, status, timeout: 10_000)

  defp step(snapshot, id), do: Enum.find(snapshot.steps, &(&1.id == id))

  defp children(i) do
    {:ok, %{workflows: list}} = Loom.list(i, @context, search: "map-child")
    list
  end

  test "map steps are validated with the definition" do
    assert {:ok, _} = Loom.Workflow.validate(parent(child()))

    for {definition, reason} <- [
          {parent(child(), dependencies: []), :map_dependency_required},
          {parent(child(), input: ["not", "an", "object"]), :map_input_object_required},
          {parent(child(), max_items: 65), :invalid_integer},
          {parent(child(), on_item_failure: :ignore), :invalid_enum},
          # 64 items of a child that itself has a child exceed the 64-child tree limit.
          {parent(new("nested") |> Loom.Workflow.child("c", child(), %{}), max_items: 64),
           :child_graph_limit_exceeded}
        ] do
      assert {:error, %{reason: ^reason}} = Loom.Workflow.validate(definition)
    end

    assert {:ok, _} = Loom.Workflow.validate(parent(child(), max_items: 64))
  end

  test "one child per item, joined in item order with the shared input", %{i: i} do
    run =
      run!(i, parent(child(), input: %{"style" => "brief"}), "m1", %{"docs" => ["a", "b", "c"]})

    {:ok, done} = await(i, run, :completed)
    fan = step(done, "fan")

    assert [
             %{"status" => "completed", "workflow_id" => first, "output" => %{"check" => a}},
             %{"status" => "completed", "output" => %{"check" => b}},
             %{"status" => "completed", "output" => %{"check" => c}}
           ] = fan.output["items"]

    assert [a, b, c] == [
             %{"up" => "A", "index" => 0, "style" => "brief"},
             %{"up" => "B", "index" => 1, "style" => "brief"},
             %{"up" => "C", "index" => 2, "style" => "brief"}
           ]

    assert length(fan.child_workflow_ids) == 3 and hd(fan.child_workflow_ids) == first
    assert length(children(i)) == 3
  end

  test "an empty list completes with no children; a bad list fails the step", %{i: i} do
    {:ok, empty} = await(i, run!(i, parent(child()), "m-empty", %{"docs" => []}), :completed)
    assert step(empty, "fan").output == %{"items" => []}

    for {input, reason} <- [
          {%{"docs" => "a"}, "map_over_not_list"},
          {%{}, "map_over_not_list"},
          {%{"docs" => ["a", "b", "c", "d", "e"]}, "map_too_many_items"}
        ] do
      id = "m-bad-#{reason}-#{map_size(input)}"
      {:ok, failed} = await(i, run!(i, parent(child()), id, input), :failed)
      assert step(failed, "fan").output == %{"reason" => reason}
    end

    assert children(i) == []
  end

  test "under on_item_failure fail, the first failed child cancels its running siblings",
       %{i: i} do
    run = run!(i, parent(child(true)), "m-fail", %{"docs" => ["a", "bad", "c"]})
    {:ok, failed} = await(i, run, :failed)

    assert %{"reason" => "map_item_failed", "index" => 1, "child_workflow_id" => bad} =
             step(failed, "fan").output

    statuses = Map.new(children(i), &{&1.workflow_id, &1.status})
    assert statuses[bad] == :failed
    assert statuses |> Map.delete(bad) |> Map.values() |> Enum.all?(&(&1 == :cancelled))
  end

  test "under on_item_failure continue, every child runs and reports its status", %{i: i} do
    run =
      run!(i, parent(child(), on_item_failure: :continue), "m-cont", %{
        "docs" => ["a", "bad", "c"]
      })

    {:ok, done} = await(i, run, :completed)

    assert [
             %{"status" => "completed", "output" => %{"check" => %{"up" => "A"}}},
             %{"status" => "failed", "output" => :null},
             %{"status" => "completed", "output" => %{"check" => %{"up" => "C"}}}
           ] = step(done, "fan").output["items"]
  end

  test "cancelling the parent stops every running child", %{i: i} do
    run = run!(i, parent(child(true)), "m-cancel", %{"docs" => ["a", "b"]})

    Stream.repeatedly(fn -> Process.sleep(20) && children(i) end)
    |> Enum.find(&(length(&1) == 2 and Enum.all?(&1, fn c -> c.status == :running end)))

    {:ok, %{revision: revision}} = Loom.get(i, @context, run)

    {:ok, _} =
      Loom.cancel(i, @context, %{
        schema_version: 1,
        workflow_id: run,
        command_id: "stop",
        expected_revision: revision,
        reason: "test"
      })

    {:ok, _} = await(i, run, :cancelled)
    # A child stopped mid-step by its stopping parent may end failed rather than
    # cancelled, as with declared child steps; none keeps running.
    assert Enum.all?(children(i), &(&1.status in [:cancelled, :failed]))
  end
end
