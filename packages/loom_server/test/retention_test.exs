# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.RetentionTest do
  # The server's background retention: archives (when configured), then deletes
  # finished runs older than its age.
  use ExUnit.Case, async: false
  @moduletag :postgres

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Echo do
    def execute(envelope, _), do: Loom.Operation.result(envelope, :completed, %{"ok" => true})
  end

  @context %{
    schema_version: 1,
    scope: %{application: "app", tenant: "t", resource: "retention"},
    actor: %{id: "operator", authority_ref: "grant"}
  }

  defp start(extra) do
    name = :"retention_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Loom,
       [
         id: "retention-#{System.unique_integer([:positive])}",
         name: name,
         storage: Loom.ServerTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{{"echo", "1"} => %{module: Echo, options: %{}, effect: :read_only}}
       ] ++ extra},
      id: name
    )

    name
  end

  defp runs(i, n) do
    definition =
      Loom.Workflow.new("plain",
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
      |> Loom.Workflow.operation("work", "echo", "1", input: %{})

    for k <- 1..n do
      {:ok, %{workflow_id: run}} =
        Loom.submit(i, @context, Loom.Workflow.submission(definition, "r#{k}", "r#{k}", %{}))

      {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed)
      run
    end
  end

  defp gone?(i, runs),
    do: Enum.all?(runs, &match?({:error, %{code: :not_found}}, Loom.get(i, @context, &1)))

  defp eventually(f, tries \\ 100) do
    cond do
      f.() -> true
      tries == 0 -> false
      true -> Process.sleep(100) && eventually(f, tries - 1)
    end
  end

  test "finished runs older than its age are deleted in the background, more than a page of them" do
    i = start([])
    runs = runs(i, 10)

    start_supervised!(
      {Loom.Server.Retention, instance: i, context: @context, age_ms: 0, interval_ms: 100}
    )

    assert eventually(fn -> gone?(i, runs) end),
           "runs left: #{inspect(Enum.reject(runs, &gone?(i, [&1])))}"

    assert {:ok, %{min_age_ms: 0}} = Loom.Lifecycle.policy_get(i, @context, %{})
  end

  test "with an archive, each run is archived before it goes" do
    directory =
      Path.join(System.tmp_dir!(), "loom-retention-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    i = start(archive: %{module: :loom_archive_files, options: %{directory: directory}})
    runs = runs(i, 3)

    start_supervised!(
      {Loom.Server.Retention,
       instance: i, context: @context, age_ms: 0, interval_ms: 100, archive: true}
    )

    assert eventually(fn -> gone?(i, runs) end)

    for run <- runs,
        do:
          assert(
            {:ok, %{state: :expired}} =
              Loom.Lifecycle.archive_read(i, @context, %{workflow_id: run})
          )
  end
end
