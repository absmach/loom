# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomRetentionTest do
  # Rolling retention (`retention_expire`): finished runs older than the policy's
  # age are deleted in an open namespace, children before their parents, and with
  # an archive only once archived.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Echo do
    @behaviour Loom.Operation
    def execute(envelope, _), do: Loom.Operation.result(envelope, :completed, %{"ok" => true})
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "retention"},
    actor: %{id: "operator", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 4,
    max_attempts: 1,
    max_duration_ms: 60_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  defp start(storage, extra \\ []) do
    start_supervised!(
      {Loom,
       [
         id: Loom.PostgresTestStorage.id(),
         storage: storage,
         authorization: %{module: Policy, options: %{}},
         operations: %{{"echo", "1"} => %{module: Echo, options: %{}, effect: :read_only}}
       ] ++ extra},
      id: make_ref()
    )
  end

  defp plain,
    do:
      Loom.Workflow.new("plain", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("work", "echo", "1", input: %{})

  defp submit(i, definition, id) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, %{}))

    run
  end

  defp age(i, ms) do
    {:ok, policy} = Loom.Lifecycle.policy_get(i, @context, %{})

    {:ok, _} =
      Loom.Lifecycle.policy_set(
        i,
        @context,
        policy
        |> Map.take([:max_workflows, :max_hot_workflows, :max_history_rows, :max_lifecycle_rows])
        |> Map.merge(%{
          min_age_ms: ms,
          expected_revision: policy.revision,
          command_id: "age-#{policy.revision}"
        })
      )
  end

  defp expire(i, after_id \\ ""),
    do: Loom.Lifecycle.retention_expire(i, @context, %{after_id: after_id, limit: 8})

  # Every call of a full scan, until one deletes nothing and has nothing after.
  defp sweep(i, after_id \\ "", calls \\ []) do
    {:ok, %{workflow_ids: ids, next_after: next}} = expire(i, after_id)
    calls = calls ++ [ids]

    cond do
      next not in [nil, :null] -> sweep(i, next, calls)
      ids != [] -> sweep(i, "", calls)
      true -> calls
    end
  end

  # A run just finished may still be settling (its notifications go out within a
  # second or so): retention leaves it for a later round.
  defp eventually(f, tries \\ 100) do
    case f.() do
      false when tries > 0 -> Process.sleep(100) && eventually(f, tries - 1)
      result -> result
    end
  end

  @tag :postgres
  test "finished runs older than the age go, children before their parents" do
    i = start(Loom.PostgresTestStorage.storage())
    age(i, 86_400_000)

    child =
      Loom.Workflow.new("kid", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("work", "echo", "1", input: %{})

    parent =
      Loom.Workflow.new("parent", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.child("c", child, %{})

    holding =
      Loom.Workflow.new("holding", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.wait("hold", "go", 60_000)

    a = submit(i, plain(), "a")
    p = submit(i, parent, "p")
    held = submit(i, holding, "held")
    {:ok, _} = Loom.Testing.await_status(i, @context, a, :completed)
    {:ok, _} = Loom.Testing.await_status(i, @context, p, :completed)

    # Too young.
    assert {:ok, %{workflow_ids: []}} = expire(i)

    age(i, 0)

    calls =
      eventually(fn ->
        Process.put(:calls, (Process.get(:calls) || []) ++ sweep(i))
        length(List.flatten(Process.get(:calls))) == 3 && Process.get(:calls)
      end)

    assert calls, "not every finished run went: #{inspect(Process.get(:calls))}"
    gone = List.flatten(calls)
    assert a in gone and p in gone
    [kid] = gone -- [a, p]

    assert Enum.find_index(calls, &(kid in &1)) < Enum.find_index(calls, &(p in &1)),
           "the parent went with its child still there"

    refute held in gone

    for run <- gone, do: assert({:error, %{code: :not_found}} = Loom.get(i, @context, run))
    {:ok, _} = Loom.get(i, @context, held)

    # A repeated submission of a deleted run starts it again, under the same ID.
    assert submit(i, plain(), "a") == a
    {:ok, _} = Loom.Testing.await_status(i, @context, a, :completed)
  end

  @tag :postgres
  test "with an archive, a run is archived before it goes, and its archive stays readable" do
    directory =
      Path.join(System.tmp_dir!(), "loom-retention-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)

    i =
      start(Loom.PostgresTestStorage.storage(),
        archive: %{module: :loom_archive_files, options: %{directory: directory}}
      )

    age(i, 0)
    run = submit(i, plain(), "archived")
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed)
    assert {:ok, %{workflow_ids: []}} = expire(i)

    prepare = %{workflow_id: run, expected_revision: done.revision, command_id: "prepare"}

    {:ok, %{manifest_digest: digest}} =
      eventually(fn ->
        case Loom.Lifecycle.archive_prepare(i, @context, prepare) do
          {:error, %{code: :archive_unsettled}} -> false
          result -> result
        end
      end)

    {:ok, %{state: :pruned}} =
      Loom.Lifecycle.archive_prune(
        i,
        @context,
        Map.merge(prepare, %{command_id: "prune", manifest_digest: digest})
      )

    assert {:ok, %{workflow_ids: [^run]}} = expire(i)
    assert {:error, %{code: :not_found}} = Loom.get(i, @context, run)

    assert {:ok, %{snapshot: %{status: :completed}}} =
             Loom.Lifecycle.archive_read(i, @context, %{workflow_id: run})
  end

  test "at most eight a call, and only on PostgreSQL" do
    i = start(:ets)

    assert {:error, %{code: :invalid_request}} =
             Loom.Lifecycle.retention_expire(i, @context, %{after_id: "", limit: 9})

    assert {:error, %{code: :unsupported_profile}} = expire(i)
  end
end
