defmodule LoomMemoryTest do
  # Keyed durable state: journaled code reads and writes memory that outlives runs.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      {:ok, %{"value" => before}} = Loom.Journal.get_memory(options, "before", "profiles", "u1")

      {:ok, %{"value" => now}} =
        Loom.Journal.update_memory(options, "visit", "profiles", "u1", fn value ->
          # A concurrent writer changes the key between this read and its write.
          case :persistent_term.get(:loom_memory_interfere, nil) do
            nil ->
              :ok

            {instance, context} ->
              :persistent_term.erase(:loom_memory_interfere)
              {:ok, _} = Loom.put_memory(instance, context, "profiles", "u1", %{"visits" => 10})
          end

          Map.update(value || %{}, "visits", 1, &(&1 + 1))
        end)

      if :persistent_term.get(:loom_memory_crash, false) do
        :persistent_term.erase(:loom_memory_crash)
        raise "crash after writing"
      end

      {:ok, claim} =
        Loom.Journal.put_memory(options, "claim", "locks", "u1", envelope.workflow_id,
          expected_revision: 0
        )

      Loom.Operation.result(envelope, :completed, %{
        "before" => before,
        "now" => now,
        "claimed" => claim["written"]
      })
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "memory"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  setup do
    on_exit(fn ->
      :persistent_term.erase(:loom_memory_crash)
      :persistent_term.erase(:loom_memory_interfere)
    end)

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"agent", "1"} => %{module: Agent, options: %{}, effect: :read_only, journaled: true}
         }}
      )

    %{i: i}
  end

  defp run(i, id) do
    d =
      Loom.Workflow.new("memory",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 4,
          max_attempts: 4,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("agent", "agent", "1")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, %{}))

    case Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000) do
      {:ok, done} ->
        {run, hd(done.steps).output}

      other ->
        {:ok, got} = Loom.get(i, @context, run)
        {:ok, journal} = Loom.journal(i, @context, run, "agent")
        flunk("run did not complete: #{inspect({other, got.steps, journal}, limit: :infinity)}")
    end
  end

  test "memory outlives runs, and a retried attempt does not write again", %{i: i} do
    :persistent_term.put(:loom_memory_crash, true)
    {first, output} = run(i, "first")
    assert output == %{"before" => :null, "now" => %{"visits" => 1}, "claimed" => true}

    # The crashed attempt had written; its retry got the recorded results back.
    assert {:ok, %{value: %{"visits" => 1}, revision: r1, updated_by: by}} =
             Loom.get_memory(i, @context, "profiles", "u1")

    assert by == %{workflow_id: first, step_id: "agent"}

    {_, output} = run(i, "second")

    assert output == %{
             "before" => %{"visits" => 1},
             "now" => %{"visits" => 2},
             "claimed" => false
           }

    assert {:ok, %{revision: r2}} = Loom.get_memory(i, @context, "profiles", "u1")
    assert r2 > r1

    assert {:ok, %{value: ^first}} = Loom.get_memory(i, @context, "locks", "u1")

    # A rewound run reads memory afresh and writes its new value.
    {:ok, %{workflow_id: again}} =
      Loom.rewind(i, @context, %{
        schema_version: 1,
        command_id: "again",
        workflow_id: first,
        step_id: "agent"
      })

    {:ok, done} = Loom.Testing.await_status(i, @context, again, :completed, timeout: 10_000)
    assert %{"before" => %{"visits" => 2}, "now" => %{"visits" => 3}} = hd(done.steps).output
  end

  test "update_memory reads again when another writer got there first", %{i: i} do
    :persistent_term.put(:loom_memory_interfere, {i, @context})
    {run, output} = run(i, "contended")
    assert output["now"] == %{"visits" => 11}

    {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "agent")
    puts = for %{key: "visit:put:" <> _, result: r} <- entries, do: r["written"]
    assert puts == [false, true]
  end

  test "hosts read, write and delete memory with revisions", %{i: i} do
    assert {:ok, %{value: :null, revision: 0}} = Loom.get_memory(i, @context, "notes", "k")

    assert {:error, %{code: :stale_revision}} =
             Loom.put_memory(i, @context, "notes", "k", %{"a" => 1}, expected_revision: 3)

    assert {:ok, %{written: true, revision: r}} =
             Loom.put_memory(i, @context, "notes", "k", %{"a" => 1}, expected_revision: 0)

    assert {:error, %{code: :stale_revision}} =
             Loom.put_memory(i, @context, "notes", "k", %{"a" => 2}, expected_revision: 0)

    assert {:ok, %{written: true, revision: r2}} =
             Loom.put_memory(i, @context, "notes", "k", %{"a" => 2}, expected_revision: r)

    assert {:ok, %{value: %{"a" => 2}, updated_by: %{actor_id: "user"}}} =
             Loom.get_memory(i, @context, "notes", "k")

    # Another scope does not see it.
    other = put_in(@context, [:scope, :tenant], "other")
    assert {:ok, %{revision: 0}} = Loom.get_memory(i, other, "notes", "k")

    assert {:error, %{code: :stale_revision}} =
             Loom.delete_memory(i, @context, "notes", "k", expected_revision: r)

    assert {:ok, %{deleted: true}} =
             Loom.delete_memory(i, @context, "notes", "k", expected_revision: r2)

    assert {:ok, %{deleted: false}} = Loom.delete_memory(i, @context, "notes", "k")

    # Revisions are never reused, even after a delete.
    assert {:ok, %{revision: r3}} = Loom.put_memory(i, @context, "notes", "k", 1)
    assert r3 > r2

    big = String.duplicate("x", 70_000)

    assert {:error, %{code: :memory_value_too_large}} =
             Loom.put_memory(i, @context, "notes", "k", big)
  end
end
