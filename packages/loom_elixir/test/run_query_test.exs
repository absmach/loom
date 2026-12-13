# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomRunQueryTest do
  # A query is kept only while its asker waits for the answer. An asker that
  # goes away (a dropped HTTP stream, a killed process) leaves nothing behind,
  # and what an instance that stopped mid-query left is cleared by the run's
  # next query.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule NeverHere do
    @behaviour Loom.Operation
    def execute(_, _), do: raise("a remote step ran in the instance")
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "run-query"},
    actor: %{id: "worker", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 4,
    max_attempts: 3,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         [
           id: Loom.PostgresTestStorage.id(),
           storage: Loom.PostgresTestStorage.storage(),
           authorization: %{module: Policy, options: %{}},
           operations: %{
             {"remote", "1"} => %{
               module: NeverHere,
               options: %{},
               effect: :idempotent_mutation,
               dispatch: :remote,
               lease_ms: 60_000
             }
           }
         ]}
      )

    d =
      Loom.Workflow.new("queried", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("r", "remote", "1", input: %{})

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "q", "q", %{}))

    attempt =
      Enum.find_value(1..200, fn _ ->
        case Loom.Workers.pending(i, @context, %{workflow_id: run}) do
          {:ok, %{attempts: [%{attempt_id: a}]}} -> a
          _ -> Process.sleep(50) && nil
        end
      end) || flunk("no attempt offered")

    held = %{workflow_id: run, attempt_id: attempt, claim_id: "c"}
    {:ok, _} = Loom.Workers.claim(i, @context, held)
    {:ok, _} = Loom.Workers.start(i, @context, held)
    %{i: i, run: run, held: held}
  end

  defp kept(i) do
    store = :loom_services.store(:loom_instance.options(i))

    rows =
      case :loom_store.list(store, :capacity_controls) do
        {:ok, rows} -> rows
        rows -> rows
      end

    for {:capacity_control, {kind, _} = id, _} <- rows,
        kind in [:run_query, :run_query_index],
        do: id
  end

  # A query no asker waits for any more, stored as dispatch stores one.
  defp put_left(i, run, held, deadline) do
    store = :loom_services.store(:loom_instance.options(i))

    :ok =
      :loom_store.transaction(store, fn ->
        :ok =
          :loom_store.put(
            store,
            :capacity_controls,
            {:capacity_control, {:run_query, "left"},
             %{
               version: 1,
               workflow_id: run,
               attempts: [held.attempt_id],
               name: "status",
               args: :null,
               deadline: deadline,
               answer: :none
             }}
          )

        :loom_store.put(
          store,
          :capacity_controls,
          {:capacity_control, {:run_query_index, run}, %{version: 1, ids: ["left"]}}
        )
      end)
  end

  defp offered(i, held) do
    {:ok, %{queries: [q]}} =
      Loom.Workers.queries(i, @context, %{attempts: [held], wait_ms: 5_000})

    q
  end

  test "an answered query is not kept", %{i: i, run: run, held: held} do
    asker = Task.async(fn -> Loom.query(i, @context, run, "status", %{"a" => 1}) end)
    q = offered(i, held)

    assert {:ok, %{answered: true}} =
             Loom.Workers.query_answer(
               i,
               @context,
               Map.merge(held, %{query_id: q.query_id, result: %{"ok" => true}})
             )

    assert {:ok, %{result: %{"ok" => true}}} = Task.await(asker)
    assert kept(i) == []
  end

  test "an answer after the timeout is not taken", %{i: i, run: run, held: held} do
    asker = Task.async(fn -> Loom.query(i, @context, run, "status", :null, timeout_ms: 300) end)
    q = offered(i, held)
    assert {:error, %{code: :query_timeout}} = Task.await(asker)

    # The worker learns its answer reached nobody.
    assert {:error, %{code: :not_found}} =
             Loom.Workers.query_answer(
               i,
               @context,
               Map.merge(held, %{query_id: q.query_id, result: 1})
             )

    assert kept(i) == []
  end

  test "an answer past the deadline is refused while the query is still kept", %{
    i: i,
    run: run,
    held: held
  } do
    put_left(i, run, held, System.system_time(:millisecond) - 1)

    assert {:ok, %{answered: false}} =
             Loom.Workers.query_answer(
               i,
               @context,
               Map.merge(held, %{query_id: "left", result: 1})
             )
  end

  test "a query whose asker is gone is not kept", %{i: i, run: run, held: held} do
    {asker, ref} =
      spawn_monitor(fn -> Loom.query(i, @context, run, "status", :null, timeout_ms: 30_000) end)

    q = offered(i, held)
    assert kept(i) != []
    Process.exit(asker, :kill)
    assert_receive {:DOWN, ^ref, :process, ^asker, :killed}

    assert Enum.find_value(1..100, fn _ -> kept(i) == [] or (Process.sleep(20) && false) end),
           "still kept: #{inspect(kept(i))}"

    # The worker's answer finds nothing to answer.
    assert {:error, %{code: :not_found}} =
             Loom.Workers.query_answer(
               i,
               @context,
               Map.merge(held, %{query_id: q.query_id, result: 1})
             )
  end

  test "what a stopped instance left is cleared by the run's next query", %{
    i: i,
    run: run,
    held: held
  } do
    # As an instance stopped while its asker waited would leave it.
    put_left(i, run, held, System.system_time(:millisecond) - 1_000)

    assert {:error, %{code: :query_timeout}} =
             Loom.query(i, @context, run, "status", :null, timeout_ms: 100)

    assert kept(i) == []
  end
end
