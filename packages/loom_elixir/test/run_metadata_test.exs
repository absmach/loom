# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomRunMetadataTest do
  # Mutable run metadata: steps and the application set and delete keys while the
  # run works; clients read them in the run projection.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # Reports progress, then waits so the run stays active.
  defmodule Work do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      {:ok, _} = Loom.RunMetadata.set(options, "phase", "indexing")
      {:ok, _} = Loom.RunMetadata.update(options, [%{op: "set", key: "progress", value: 0.5}])

      case Loom.Journal.wait(options, "go", "go", 60_000) do
        {:ok, _} ->
          {:ok, _} = Loom.RunMetadata.set(options, "phase", "done")
          Loom.Operation.result(envelope, :completed, %{})

        :timeout ->
          Loom.Operation.result(envelope, :completed, %{})
      end
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "metadata"},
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
           {"meta.work", "1"} => %{
             module: Work,
             options: %{},
             effect: :read_only,
             journaled: true
           }
         }}
      )

    %{i: i}
  end

  test "steps and the application update metadata that the run reports", %{i: i} do
    definition =
      Loom.Workflow.new("meta",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 2,
          max_attempts: 3,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("work", "meta.work", "1")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, "m1", "m1", %{}))

    snapshot =
      Enum.find_value(1..200, fn _ ->
        {:ok, s} = Loom.get(i, @context, run)
        if hd(s.steps).status == :waiting_signal, do: s, else: Process.sleep(20) && nil
      end)

    assert snapshot.metadata == %{"phase" => "indexing", "progress" => 0.5}

    assert {:ok, %{metadata: %{"progress" => 1, "phase" => "indexing"} = m}} =
             Loom.update_metadata(i, @context, %{
               workflow_id: run,
               updates: [%{op: "set", key: "progress", value: 1}, %{op: "delete", key: "missing"}]
             })

    refute Map.has_key?(m, "missing")

    assert {:error, %{code: :metadata_limit_reached}} =
             Loom.update_metadata(i, @context, %{
               workflow_id: run,
               updates: [%{op: "set", key: "blob", value: String.duplicate("x", 70_000)}]
             })

    assert {:error, %{code: :invalid_request}} =
             Loom.update_metadata(i, @context, %{
               workflow_id: run,
               updates: [%{op: "set", key: ""}]
             })

    {:ok, s} = Loom.get(i, @context, run)

    {:ok, _} =
      Loom.signal(i, @context, %{
        schema_version: 1,
        command_id: "go",
        workflow_id: run,
        expected_revision: s.revision,
        step_id: "work",
        signal_name: "go",
        value: true
      })

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    # Not journaled: the resumed attempt ran the handler again and wrote again.
    assert done.metadata == %{"phase" => "done", "progress" => 0.5}

    assert {:error, %{code: :workflow_not_active}} =
             Loom.update_metadata(i, @context, %{
               workflow_id: run,
               updates: [%{op: "delete", key: "phase"}]
             })
  end
end
