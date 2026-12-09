# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.BudgetTest do
  use ExUnit.Case, async: true

  defmodule Policy do
    def authorize(action, _, _, %{table: table}) do
      if :ets.member(table, action), do: :deny, else: :allow
    end
  end

  defmodule Operation do
    def execute(envelope, %{owner: owner}) do
      send(owner, {:executing, self(), envelope})

      receive do
        {:finish, outcome} ->
          Loom.Operation.result(envelope, outcome, %{},
            usage_microunits: 10,
            receipt_ref: "verified-usage"
          )
      after
        5000 -> raise "fixture worker not released"
      end
    end
  end

  defp setup_instance(budget) do
    table = :ets.new(:budget_authority, [:public, :set])

    operation = %{
      module: Operation,
      options: %{owner: self()},
      effect: :read_only,
      reserve_microunits: 10
    }

    options = [
      id: "budget-sdk-#{System.unique_integer([:positive])}",
      storage: :ets,
      capacity: %{max_workers: 1},
      authorization: %{module: Policy, options: %{table: table}},
      operations: %{{"fixture.draft", "1"} => operation, {"fixture.review", "1"} => operation}
    ]

    options = if budget, do: Keyword.put(options, :budget_microunits, budget), else: options
    instance = start_supervised!({Loom, options})

    context = %{
      schema_version: 1,
      scope: %{application: "sdk", tenant: "tenant", resource: "workspace"},
      actor: %{id: "operator", authority_ref: "grant"}
    }

    definition = put_in(Loom.Testing.fixture(), [:limits, :max_cost_microunits], 100)
    {instance, context, table, definition}
  end

  defp change(instance, context, id, limit) do
    {:ok, current} = Loom.budget(instance, context)
    command = Loom.Budget.change(current, id, limit, "Reviewed cumulative budget")
    assert {:ok, receipt} = Loom.set_budget(instance, context, command)
    {command, receipt}
  end

  test "lowering preserves queued reservations, reaches existing coordinators and never resets spend" do
    {instance, context, table, definition} = setup_instance(20)

    assert {:ok, %{revision: 0, budget_microunits: 20, enabled: true}} =
             Loom.budget(instance, context)

    assert {:ok, %{workflow_id: active}} =
             Loom.submit(
               instance,
               context,
               Loom.Workflow.submission(definition, "active", "active", %{})
             )

    assert_receive {:executing, worker, %{budget: %{reserved_microunits: 10}}}, 1000
    one_step = %{definition | steps: [hd(definition.steps)]}

    assert {:ok, %{workflow_id: queued}} =
             Loom.submit(
               instance,
               context,
               Loom.Workflow.submission(one_step, "queued", "queued", %{})
             )

    await(fn ->
      {:ok, run} = Loom.get(instance, context, queued)
      match?([%{status: :queued, budget: %{status: :reserved}}], hd(run.steps).attempts)
    end)

    {zero, receipt} = change(instance, context, "lower", 0)
    send(worker, {:finish, :completed})
    assert_receive {:executing, queued_worker, %{budget: %{reserved_microunits: 10}}}, 1000
    send(queued_worker, {:finish, :completed})
    assert {:ok, _} = Loom.Testing.await_status(instance, context, queued, :completed)
    assert {:ok, failed} = Loom.Testing.await_status(instance, context, active, :failed)
    review = Enum.find(failed.steps, &(&1.id == "review"))

    assert [
             %{
               budget: %{
                 status: :denied,
                 reason: :instance_budget_exhausted,
                 limit_at_admission: 0
               },
               capacity: %{status: :denied}
             }
           ] = review.attempts

    refute_receive {:executing, _, _}, 50
    change(instance, context, "raise", 30)
    assert {:ok, ^receipt} = Loom.set_budget(instance, context, zero)
    assert {:ok, ^receipt} = Loom.budget_result(instance, context, "lower")
    assert {:ok, %{revision: 2, budget_microunits: 30}} = Loom.budget(instance, context)
    assert {:ok, %{status: :failed}} = Loom.get(instance, context, active)

    assert {:ok, %{workflow_id: next}} =
             Loom.submit(
               instance,
               context,
               Loom.Workflow.submission(one_step, "next", "next", %{})
             )

    assert_receive {:executing, next_worker, _}, 1000
    send(next_worker, {:finish, :completed})
    assert {:ok, _} = Loom.Testing.await_status(instance, context, next, :completed)

    assert {:ok, %{workflow_id: denied}} =
             Loom.submit(
               instance,
               context,
               Loom.Workflow.submission(one_step, "exhausted", "exhausted", %{})
             )

    assert {:ok, _} = Loom.Testing.await_status(instance, context, denied, :failed)
    refute_receive {:executing, _, _}, 50
    assert {:ok, %{max_workers: 1, revision: 0}} = Loom.capacity(instance, context)

    assert {:ok, %{max_outstanding: :null, revision: 0}} =
             Loom.outstanding_capacity(instance, context)

    :ets.insert(table, {:manage_budget, true})
    assert {:error, %{code: :forbidden}} = Loom.set_budget(instance, context, zero)
    assert {:ok, ^receipt} = Loom.budget_result(instance, context, "lower")
    :ets.insert(table, {:observe_budget, true})
    assert {:error, %{code: :forbidden}} = Loom.budget(instance, context)
    assert {:error, %{code: :forbidden}} = Loom.budget_result(instance, context, "lower")
  end

  test "disabling new checks still settles original reservations and retains charges on re-enable" do
    {instance, context, _, definition} = setup_instance(10)
    one_step = %{definition | steps: [hd(definition.steps)]}

    assert {:ok, %{workflow_id: id}} =
             Loom.submit(
               instance,
               context,
               Loom.Workflow.submission(one_step, "held", "held", %{})
             )

    assert_receive {:executing, worker, %{budget: %{reserved_microunits: 10}}}, 1000
    change(instance, context, "disable", nil)
    send(worker, {:finish, :completed})
    assert {:ok, completed} = Loom.Testing.await_status(instance, context, id, :completed)
    assert hd(hd(completed.steps).attempts).budget.usage_microunits == 10
    change(instance, context, "enable", 10)

    assert {:ok, %{workflow_id: denied}} =
             Loom.submit(
               instance,
               context,
               Loom.Workflow.submission(one_step, "not-reset", "not-reset", %{})
             )

    assert {:ok, failed} = Loom.Testing.await_status(instance, context, denied, :failed)
    assert hd(hd(failed.steps).attempts).budget.reason == :instance_budget_exhausted
    refute_receive {:executing, _, _}, 50
  end

  test "a budget set after work of unknown cost blocks resuming it and never backfills usage" do
    {instance, context, _, definition} = setup_instance(nil)
    assert {:ok, %{enabled: false, budget_microunits: :null}} = Loom.budget(instance, context)

    assert {:ok, %{workflow_id: id}} =
             Loom.submit(
               instance,
               context,
               Loom.Workflow.submission(definition, "mode", "mode", %{})
             )

    assert_receive {:executing, worker, envelope}, 1000
    refute Map.has_key?(envelope, :budget)
    send(worker, {:finish, :uncertain})
    assert {:ok, before} = Loom.Testing.await_status(instance, context, id, :suspended)
    refute before.continuation.reason == :budget_history_unknown
    change(instance, context, "enable", 100)
    assert {:ok, enabled} = Loom.get(instance, context, id)
    assert enabled.continuation.reason == :budget_history_unknown
    assert enabled.steps == before.steps
    one_step = %{definition | steps: [hd(definition.steps)]}

    assert {:ok, %{workflow_id: denied}} =
             Loom.submit(
               instance,
               context,
               Loom.Workflow.submission(one_step, "unknown", "unknown", %{})
             )

    assert {:ok, failed} = Loom.Testing.await_status(instance, context, denied, :failed)
    assert hd(hd(failed.steps).attempts).budget.reason == :budget_history_unknown
    {disabled, _} = change(instance, context, "disable", nil)
    assert disabled.budget_microunits == :null
    assert {:ok, restored} = Loom.get(instance, context, id)
    assert restored.continuation.reason == before.continuation.reason
    assert restored.steps == before.steps
    refute_receive {:executing, _, _}, 50
  end

  defp await(fun, attempts \\ 100)
  defp await(_, 0), do: flunk("queued reservation did not arrive")

  defp await(fun, attempts) do
    if fun.(),
      do: :ok,
      else:
        (
          Process.sleep(10)
          await(fun, attempts - 1)
        )
  end
end
