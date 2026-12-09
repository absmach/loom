# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomRunTtlTest do
  # Submission `ttl_ms`: a run still held (by flow control or a definition pause)
  # that long after submission is cancelled as expired; a run that started is not.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "ttl"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 2,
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
         authorization: %{module: Policy, options: %{}}}
      )

    %{i: i}
  end

  defp waiting(name, options \\ []) do
    Loom.Workflow.new(
      name,
      [definition_version: "1", policy_version: "1", limits: @limits] ++ options
    )
    |> Loom.Workflow.wait("hold", "go", 60_000)
  end

  defp run!(i, definition, id, options \\ []) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, %{}, options))

    run
  end

  defp get(i, run) do
    {:ok, snapshot} = Loom.get(i, @context, run)
    snapshot
  end

  test "a run held by flow control past its ttl expires; others wait on", %{i: i} do
    definition = waiting("ttl-flow", flow: %{key: [], max_running: 1})
    before = System.system_time(:millisecond)
    running = run!(i, definition, "a", ttl_ms: 1000)
    expiring = run!(i, definition, "b", ttl_ms: 1000)
    patient = run!(i, definition, "c")

    assert %{status: :held, expired: false, expires_at_unix_ms: at} = get(i, expiring)
    assert at >= before + 1000
    assert %{expires_at_unix_ms: :null} = get(i, patient)

    {:ok, done} = Loom.Testing.await_status(i, @context, expiring, :cancelled, timeout: 8_000)
    assert done.expired
    assert %{status: :held} = get(i, patient)
    # The run that started first is not affected by its ttl.
    assert %{status: :running, expired: false} = get(i, running)
  end

  test "a run held by a definition pause past its ttl expires", %{i: i} do
    {:ok, current} = Loom.definition_pause(i, @context, "ttl-paused")

    {:ok, _} =
      Loom.set_definition_pause(i, @context, %{
        command_id: "pause",
        name: "ttl-paused",
        expected_revision: current.revision,
        paused: true,
        reason: "maintenance"
      })

    held = run!(i, waiting("ttl-paused"), "p", ttl_ms: 1000)
    assert %{status: :held} = get(i, held)
    {:ok, done} = Loom.Testing.await_status(i, @context, held, :cancelled, timeout: 8_000)
    assert done.expired
  end

  test "ttl_ms is validated", %{i: i} do
    assert {:error, %{code: _}} =
             Loom.submit(
               i,
               @context,
               Loom.Workflow.submission(waiting("ttl-bad"), "x", "x", %{}, ttl_ms: 10)
             )
  end
end
