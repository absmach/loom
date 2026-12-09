# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomRunTagsTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "tags"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  test "runs carry tags in their projection and lists filter by tag" do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}}}
      )

    definition =
      Loom.Workflow.new("tagged",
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

    submit = fn id, tags ->
      {:ok, %{workflow_id: run}} =
        Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, %{}, tags: tags))

      run
    end

    a = submit.("a", ["customer:acme", "plan:pro"])
    b = submit.("b", ["customer:globex"])

    {:ok, %{workflow_id: c}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, "c", "c", %{}))

    {:ok, run} = Loom.get(i, @context, a)
    assert run.tags == ["customer:acme", "plan:pro"]
    {:ok, untagged} = Loom.get(i, @context, c)
    assert untagged.tags == []

    {:ok, %{workflows: acme}} = Loom.list(i, @context, tag: "customer:acme")
    assert Enum.map(acme, & &1.workflow_id) == [a]
    {:ok, %{workflows: globex}} = Loom.list(i, @context, tag: "customer:globex")
    assert Enum.map(globex, & &1.workflow_id) == [b]
    {:ok, %{workflows: all}} = Loom.list(i, @context, [])
    assert length(all) == 3

    assert {:error, _} =
             Loom.submit(
               i,
               @context,
               Loom.Workflow.submission(definition, "d", "d", %{},
                 tags: [String.duplicate("x", 65)]
               )
             )
  end
end
