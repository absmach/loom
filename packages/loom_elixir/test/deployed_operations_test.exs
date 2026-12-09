# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomDeployedOperationsTest do
  # Operations added to a running instance (loom_operations, ADR 0014).
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Says do
    @behaviour Loom.Operation
    def execute(envelope, %{says: says}),
      do: Loom.Operation.result(envelope, :completed, %{"says" => says})
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "deployed"},
    actor: %{id: "ops", authority_ref: "grant"}
  }

  defp entry(says), do: %{module: Says, options: %{says: says}, effect: :read_only}

  defp submit(i, id, operation) do
    definition =
      Loom.Workflow.new("deployed-#{operation}",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 2,
          max_attempts: 1,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("call", operation, "1")

    Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, %{}))
  end

  defp says(i, run) do
    {:ok, snapshot} = Loom.Testing.await_status(i, @context, run, :completed)
    hd(snapshot.steps).output["says"]
  end

  test "a running instance gains and loses operations, and the host's own always win" do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{{"host.op", "1"} => entry("host")}}
      )

    options = :loom_instance.options(i)
    assert {:error, _} = submit(i, "early", "new.op")

    :ok =
      :loom_operations.put(options, %{
        {"new.op", "1"} => entry("deployed"),
        {"host.op", "1"} => entry("an impostor")
      })

    {:ok, %{workflow_id: run}} = submit(i, "new", "new.op")
    assert says(i, run) == "deployed"
    {:ok, %{workflow_id: run}} = submit(i, "host", "host.op")
    assert says(i, run) == "host"

    :ok = :loom_operations.remove(options, [{"new.op", "1"}, {"host.op", "1"}])
    assert {:error, _} = submit(i, "late", "new.op")
    {:ok, %{workflow_id: run}} = submit(i, "host-again", "host.op")
    assert says(i, run) == "host"
  end
end
