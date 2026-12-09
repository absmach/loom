# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomReplayTest do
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

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "replay"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  test "a run is replayed with its original or a new input" do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{{"echo", "1"} => %{module: Echo, options: %{}, effect: :read_only}}}
      )

    definition =
      Loom.Workflow.new("echo",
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
      |> Loom.Workflow.operation("echo", "echo", "1")

    {:ok, %{workflow_id: original}} =
      Loom.submit(
        i,
        @context,
        Loom.Workflow.submission(definition, "o", "o", %{"q" => 1}, tags: ["batch:7"])
      )

    {:ok, _} = Loom.Testing.await_status(i, @context, original, :completed, timeout: 10_000)

    {:ok, %{workflow_id: same}} =
      Loom.replay(i, @context, %{schema_version: 1, command_id: "r1", workflow_id: original})

    {:ok, %{workflow_id: edited}} =
      Loom.replay(i, @context, %{
        schema_version: 1,
        command_id: "r2",
        workflow_id: original,
        input: %{"q" => 2}
      })

    {:ok, a} = Loom.Testing.await_status(i, @context, same, :completed, timeout: 10_000)
    {:ok, b} = Loom.Testing.await_status(i, @context, edited, :completed, timeout: 10_000)
    assert hd(a.steps).output == %{"q" => 1} and hd(b.steps).output == %{"q" => 2}
    assert a.replayed_from == original and b.replayed_from == original
    assert a.tags == ["batch:7"]

    # Replaying with the same command ID returns the same run.
    assert {:ok, %{workflow_id: ^same}} =
             Loom.replay(i, @context, %{
               schema_version: 1,
               command_id: "r1",
               workflow_id: original
             })

    assert {:error, %{code: :not_found}} =
             Loom.replay(i, @context, %{
               schema_version: 1,
               command_id: "r3",
               workflow_id: "wf-missing"
             })
  end
end
