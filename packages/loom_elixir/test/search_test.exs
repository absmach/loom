# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomSearchTest do
  # Search attributes: list and count runs by conditions on their metadata (set by
  # steps or the application) and their input.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "search"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{}}
      )

    # Runs that wait, so their metadata can still change.
    definition =
      Loom.Workflow.new("ticket",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 1,
          max_attempts: 1,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.wait("hold", "go", 60_000)

    runs =
      for {name, input, metadata} <- [
            {"r1", %{"customer" => "acme", "amount" => 10},
             %{"stage" => "review", "score" => 0.9}},
            {"r2", %{"customer" => "globex", "amount" => 40},
             %{"stage" => "draft", "score" => 0.4}},
            {"r3", %{"customer" => "acme", "amount" => 70}, nil}
          ],
          into: %{} do
        {:ok, %{workflow_id: id}} =
          Loom.submit(i, @context, Loom.Workflow.submission(definition, name, name, input))

        if metadata do
          updates = Enum.map(metadata, fn {k, v} -> %{op: "set", key: k, value: v} end)
          {:ok, _} = Loom.update_metadata(i, @context, %{workflow_id: id, updates: updates})
        end

        {name, id}
      end

    %{i: i, runs: runs}
  end

  defp found(i, runs, where) do
    {:ok, %{workflows: list}} = Loom.list(i, @context, where: where, limit: 100)
    names = Map.new(runs, fn {name, id} -> {id, name} end)
    list |> Enum.map(&names[&1.workflow_id]) |> Enum.sort()
  end

  test "runs are found by metadata and input conditions", %{i: i, runs: runs} do
    assert found(i, runs, [%{path: ["metadata", "stage"], equals: "review"}]) == ["r1"]
    assert found(i, runs, [%{path: ["metadata", "score"], gte: 0.4}]) == ["r1", "r2"]
    assert found(i, runs, [%{path: ["metadata", "stage"], exists: false}]) == ["r3"]
    assert found(i, runs, [%{path: ["input", "customer"], equals: "acme"}]) == ["r1", "r3"]

    # All conditions must match, across metadata and input.
    assert found(i, runs, [
             %{path: ["input", "customer"], in: ["acme", "initech"]},
             %{path: ["input", "amount"], gt: 20}
           ]) == ["r3"]

    assert found(i, runs, [
             %{path: ["metadata", "stage"], starts_with: "dr"},
             %{path: ["input", "amount"], lt: 50}
           ]) == ["r2"]

    # A group gives "or" across metadata and input.
    assert found(i, runs, [
             Loom.EventTrigger.any_of([
               %{path: ["metadata", "stage"], equals: "draft"},
               %{path: ["input", "amount"], gte: 70}
             ])
           ]) == ["r2", "r3"]

    assert {:error, %{reason: :invalid_search_path}} =
             Loom.list(i, @context,
               where: [Loom.EventTrigger.any_of([%{path: ["status"], equals: "x"}])]
             )

    # Metadata changes are searchable at once.
    {:ok, _} =
      Loom.update_metadata(i, @context, %{
        workflow_id: runs["r3"],
        updates: [%{op: "set", key: "stage", value: "review"}]
      })

    assert found(i, runs, [%{path: ["metadata", "stage"], equals: "review"}]) == ["r1", "r3"]

    # Counts follow the same conditions.
    {:ok, aggregate} =
      Loom.aggregate(i, @context,
        created_from_unix_ms: 0,
        created_before_unix_ms: System.system_time(:millisecond) + 1,
        where: [%{path: ["input", "customer"], equals: "acme"}]
      )

    assert aggregate.total == 2
  end

  test "conditions must name metadata or input and one operator", %{i: i} do
    assert {:error, %{path: [:where, 0], reason: :invalid_search_path}} =
             Loom.list(i, @context, where: [%{path: ["status"], equals: "x"}])

    assert {:error, %{path: [:where, 0], reason: :invalid_search_path}} =
             Loom.list(i, @context, where: [%{path: ["metadata"], exists: true}])

    assert {:error, %{reason: :choose_one_comparison}} =
             Loom.list(i, @context, where: [%{path: ["metadata", "a"], equals: 1, gt: 0}])
  end
end
