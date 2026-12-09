# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.OutstandingCapacityTest do
  use ExUnit.Case, async: true

  defmodule Policy do
    def authorize(action, _, _, %{table: table}) do
      if :ets.member(table, action), do: :deny, else: :allow
    end
  end

  defmodule Operation do
    def execute(envelope, %{owner: owner}) do
      send(owner, {:executing, self(), envelope.operation})

      receive do
        :finish -> Loom.Operation.result(envelope, :completed, %{})
      after
        5000 -> raise "fixture worker not released"
      end
    end
  end

  test "runtime closure reaches existing coordinators, preserves reservations and updates the public cohort" do
    table = :ets.new(:outstanding_authority, [:public, :set])
    operation = %{module: Operation, options: %{owner: self()}, effect: :read_only}

    instance =
      start_supervised!(
        {Loom,
         id: "outstanding-sdk",
         storage: :ets,
         capacity: %{max_workers: 1},
         authorization: %{module: Policy, options: %{table: table}},
         operations: %{{"fixture.draft", "1"} => operation, {"fixture.review", "1"} => operation}}
      )

    context = %{
      schema_version: 1,
      scope: %{application: "sdk", tenant: "tenant", resource: "workspace"},
      actor: %{id: "operator", authority_ref: "grant"}
    }

    assert {:ok, %{max_outstanding: :null, revision: 0} = initial} =
             Loom.outstanding_capacity(instance, context)

    definition = Loom.Testing.fixture()

    assert {:ok, %{workflow_id: active}} =
             Loom.submit(
               instance,
               context,
               Loom.Workflow.submission(definition, "active", "active", %{})
             )

    assert_receive {:executing, worker, "fixture.draft"}, 1000

    # Queue a second operation before closing admission. Its existing reservation survives.
    one_step = %{definition | steps: [hd(definition.steps)]}

    assert {:ok, %{workflow_id: queued}} =
             Loom.submit(
               instance,
               context,
               Loom.Workflow.submission(one_step, "queued", "queued", %{})
             )

    await(fn ->
      {:ok, run} = Loom.get(instance, context, queued)
      match?([%{status: :queued}], hd(run.steps).attempts)
    end)

    close = Loom.Capacity.outstanding_change(initial, "close", 0, "Drain outstanding work")
    assert {:ok, receipt} = Loom.set_outstanding_capacity(instance, context, close)
    assert receipt.previous_max_outstanding == :null

    assert {:ok, %{aggregate: %{execution: %{outstanding_reservations: reservations}}}} =
             Loom.list(instance, context, include_execution: true)

    assert %{max_outstanding: 0, limit_kind: :finite, held: 2} = reservations
    other_scope = put_in(context.scope.resource, "other")
    assert {:ok, %{max_outstanding: 0}} = Loom.outstanding_capacity(instance, other_scope)

    assert {:error, %{code: :not_found}} =
             Loom.outstanding_capacity_result(instance, other_scope, "close")

    assert {:ok, %{max_workers: 1, revision: 0}} = Loom.capacity(instance, context)

    send(worker, :finish)
    assert_receive {:executing, queued_worker, "fixture.draft"}, 1000
    send(queued_worker, :finish)
    assert {:ok, _} = Loom.Testing.await_status(instance, context, queued, :completed)
    assert {:ok, failed} = Loom.Testing.await_status(instance, context, active, :failed)
    review = Enum.find(failed.steps, &(&1.id == "review"))
    assert hd(review.attempts).capacity.status == :denied
    assert hd(review.attempts).capacity.limit_at_admission == 0
    refute_receive {:executing, _, "fixture.review"}, 50
    assert {:ok, current} = Loom.outstanding_capacity(instance, context)
    open = Loom.Capacity.outstanding_change(current, "unlimited", nil, "Maintenance completed")
    assert open.max_outstanding == :null
    assert {:ok, _} = Loom.set_outstanding_capacity(instance, context, open)
    assert {:ok, ^receipt} = Loom.set_outstanding_capacity(instance, context, close)
    assert {:ok, ^receipt} = Loom.outstanding_capacity_result(instance, context, "close")

    assert {:ok, %{max_outstanding: :null, revision: 2}} =
             Loom.outstanding_capacity(instance, context)

    assert {:ok, %{status: :failed}} = Loom.get(instance, context, active)
    refute_receive {:executing, _, _}, 50

    :ets.insert(table, {:manage_outstanding_capacity, true})
    assert {:error, %{code: :forbidden}} = Loom.set_outstanding_capacity(instance, context, open)
    assert {:ok, ^receipt} = Loom.outstanding_capacity_result(instance, context, "close")
    :ets.insert(table, {:observe_capacity, true})
    assert {:error, %{code: :forbidden}} = Loom.outstanding_capacity(instance, context)

    assert {:error, %{code: :forbidden}} =
             Loom.outstanding_capacity_result(instance, context, "close")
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
