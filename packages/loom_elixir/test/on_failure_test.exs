# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomOnFailureTest do
  # A definition's on_failure handler runs as a separate run when a run fails.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Charge do
    @behaviour Loom.Operation
    def execute(%{input: %{"workflow" => %{"fail" => true}}} = envelope, _),
      do: Loom.Operation.result(envelope, :failed, %{"reason" => "card declined"})

    def execute(envelope, _),
      do: Loom.Operation.result(envelope, :completed, %{"charged" => true})
  end

  # The handler echoes what it was told about the failed run.
  defmodule Refund do
    @behaviour Loom.Operation
    def execute(envelope, _),
      do: Loom.Operation.result(envelope, :completed, envelope.input["workflow"]["failed_run"])
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "orders"},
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
      instance(
        operations: %{
          {"shop.charge", "1"} => %{module: Charge, options: %{}, effect: :read_only},
          {"shop.refund", "1"} => %{module: Refund, options: %{}, effect: :read_only}
        }
      )

    handler =
      Loom.Workflow.new("refund", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("refund", "shop.refund", "1")

    order =
      Loom.Workflow.new("order",
        definition_version: "1",
        policy_version: "1",
        limits: @limits,
        on_failure: handler
      )
      |> Loom.Workflow.operation("charge", "shop.charge", "1")

    %{i: i, order: order}
  end

  defp instance(options) do
    spec =
      [
        id: Loom.PostgresTestStorage.id(),
        storage: Loom.PostgresTestStorage.storage(),
        authorization: %{module: Policy, options: %{}}
      ] ++ options

    start_supervised!(Supervisor.child_spec({Loom, spec}, id: :loom))
  end

  defp handlers(i) do
    {:ok, %{workflows: list}} = Loom.list(i, @context, search: "refund")
    list
  end

  test "a failed run starts its on_failure handler with the failure", %{i: i, order: order} do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(order, "o1", "o1", %{"fail" => true}))

    {:ok, _} = Loom.Testing.await_status(i, @context, run, :failed, timeout: 10_000)

    handler =
      Enum.find_value(1..200, fn _ ->
        case handlers(i) do
          [h] -> h
          _ -> Process.sleep(25) && nil
        end
      end) || flunk("no failure handler run")

    {:ok, done} =
      Loom.Testing.await_status(i, @context, handler.workflow_id, :completed, timeout: 10_000)

    assert done.handles_failure_of == run

    assert %{
             "workflow_id" => ^run,
             "name" => "order",
             "input" => %{"fail" => true},
             "failed_steps" => [
               %{"step_id" => "charge", "output" => %{"reason" => "card declined"}}
             ]
           } = hd(done.steps).output

    # Exactly one handler, however often delivery is attempted.
    Process.sleep(300)
    assert length(handlers(i)) == 1
  end

  # The failed run used up the budget: its handler waits for an operator instead
  # of failing for good, which would lose the refund.
  test "a handler the budget denies is suspended and can be resumed", %{order: order} do
    :ok = stop_supervised(:loom)
    paid = %{effect: :read_only, options: %{}, reserve_microunits: 1}

    i =
      instance(
        budget_microunits: 1,
        operations: %{
          {"shop.charge", "1"} => Map.put(paid, :module, Charge),
          {"shop.refund", "1"} => Map.put(paid, :module, Refund)
        }
      )

    limits = %{@limits | max_cost_microunits: 10}
    order = %{order | limits: limits, on_failure: %{order.on_failure | limits: limits}}

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(order, "o3", "o3", %{"fail" => true}))

    {:ok, _} = Loom.Testing.await_status(i, @context, run, :failed, timeout: 10_000)

    handler =
      Enum.find_value(1..200, fn _ ->
        case handlers(i) do
          [h] -> h.workflow_id
          _ -> Process.sleep(25) && nil
        end
      end) || flunk("no failure handler run")

    {:ok, _} = Loom.Testing.await_status(i, @context, handler, :suspended, timeout: 10_000)
    {:ok, budget} = Loom.budget(i, @context)
    {:ok, _} = Loom.set_budget(i, @context, Loom.Budget.change(budget, "more", 10, "refund"))
    {:ok, held} = Loom.get(i, @context, handler)
    {:ok, _} = Loom.resume(i, @context, Loom.Workflow.resumption(held, "go"))
    {:ok, _} = Loom.Testing.await_status(i, @context, handler, :completed, timeout: 10_000)
  end

  test "a successful run starts no handler", %{i: i, order: order} do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(order, "o2", "o2", %{}))

    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    Process.sleep(300)
    assert handlers(i) == []
  end

  test "on_failure handlers are validated and cannot nest", %{order: order} do
    assert {:ok, _} = Loom.Workflow.validate(order)
    nested = %{order | on_failure: Map.put(order.on_failure, :on_failure, order.on_failure)}
    assert {:error, %{reason: :nested_failure_handler}} = Loom.Workflow.validate(nested)
  end
end
