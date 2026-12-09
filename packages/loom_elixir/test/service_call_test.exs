# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomServiceCallTest do
  # A step runs a workflow another team exposes, in that team's scope and under
  # its authority; the caller sees only the result.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(:call_service, %{actor: %{id: "blocked"}}, _, _), do: :deny
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Quote do
    @behaviour Loom.Operation
    def execute(envelope, _), do: Loom.Operation.result(envelope, :completed, %{"amount" => 42})
  end

  defmodule Charge do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:charged, envelope.scope, envelope.input["workflow"]})
      input = envelope.input["workflow"]

      Loom.Operation.result(envelope, :completed, %{
        "charged" => input["amount"],
        "currency" => input["currency"]
      })
    end
  end

  @limits %{
    max_steps: 4,
    max_attempts: 1,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }
  @shop %{
    schema_version: 1,
    scope: %{application: "shop", tenant: "acme", resource: "orders"},
    actor: %{id: "buyer", authority_ref: "grant"}
  }

  setup do
    charge =
      Loom.Workflow.new("charge", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("charge", "billing.charge", "1")

    held =
      Loom.Workflow.new("held", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.wait("hold", "go", 600_000)

    actor = %{id: "svc-billing", authority_ref: "billing"}
    scope = %{application: "billing", resource: "payments", tenant: :caller}

    i =
      start_supervised!(
        {Loom,
         id: "service-#{System.unique_integer([:positive])}",
         storage: :ets,
         authorization: %{module: Policy, options: %{}},
         services: %{
           "billing.charge" => %{scope: scope, actor: actor, definition: charge},
           "billing.hold" => %{scope: scope, actor: actor, definition: held}
         },
         operations: %{
           {"shop.quote", "1"} => %{module: Quote, options: %{}, effect: :read_only},
           {"billing.charge", "1"} => %{
             module: Charge,
             options: %{owner: self()},
             effect: :read_only
           }
         }}
      )

    %{i: i}
  end

  defp order(service \\ "billing.charge") do
    Loom.Workflow.new("order", definition_version: "1", policy_version: "1", limits: @limits)
    |> Loom.Workflow.operation("quote", "shop.quote", "1")
    |> Loom.Workflow.service("pay", service,
      dependencies: ["quote"],
      input: %{"currency" => "EUR"},
      input_from: %{
        "amount" => ["dependencies", "quote", "amount"],
        "customer" => ["workflow", "customer"]
      }
    )
  end

  defp submit(i, context, definition, id, input \\ %{"customer" => "c-7", "secret" => "x"}) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, context, Loom.Workflow.submission(definition, id, id, input))

    run
  end

  test "the callee runs in the service's scope with only the chosen input", %{i: i} do
    run = submit(i, @shop, order(), "o1")
    {:ok, done} = Loom.Testing.await_status(i, @shop, run, :completed, timeout: 5_000)

    assert_receive {:charged, %{application: "billing", tenant: "acme", resource: "payments"},
                    input}

    assert input == %{"currency" => "EUR", "amount" => 42, "customer" => "c-7"}

    pay = Enum.find(done.steps, &(&1.id == "pay"))
    assert pay.service == "billing.charge"
    callee = pay.service_workflow_id

    assert pay.output == %{
             "service_workflow_id" => callee,
             "output" => %{"charge" => %{"charged" => 42, "currency" => "EUR"}}
           }

    # The caller cannot read the callee; the service's own scope can, and sees who called.
    assert {:error, %{code: :not_found}} = Loom.get(i, @shop, callee)

    billing = %{
      @shop
      | scope: %{application: "billing", tenant: "acme", resource: "payments"},
        actor: %{id: "svc-billing", authority_ref: "billing"}
    }

    {:ok, seen} = Loom.get(i, billing, callee)
    assert seen.called_by.workflow_id == run and seen.called_by.service == "billing.charge"
  end

  test "the host decides who may call a service", %{i: i} do
    blocked = put_in(@shop.actor.id, "blocked")
    run = submit(i, blocked, order(), "o2")
    {:ok, failed} = Loom.Testing.await_status(i, blocked, run, :failed, timeout: 5_000)
    assert Enum.find(failed.steps, &(&1.id == "pay")).output == %{"reason" => "service_forbidden"}
  end

  test "unknown services are rejected at submission", %{i: i} do
    assert {:error, %{reason: {:unknown_service, "nope"}}} =
             Loom.submit(i, @shop, Loom.Workflow.submission(order("nope"), "o3", "o3", %{}))
  end

  test "a caller that stops cancels its call", %{i: i} do
    run = submit(i, @shop, order("billing.hold"), "o4")

    callee =
      Enum.find_value(1..100, fn _ ->
        {:ok, snapshot} = Loom.get(i, @shop, run)

        Enum.find(snapshot.steps, &(&1.id == "pay")).service_workflow_id
        |> then(&(&1 != :null && &1)) ||
          (Process.sleep(50) && nil)
      end)

    {:ok, current} = Loom.get(i, @shop, run)
    {:ok, _} = Loom.cancel(i, @shop, Loom.Workflow.cancellation(current, "stop", "changed mind"))

    billing = %{
      @shop
      | scope: %{application: "billing", tenant: "acme", resource: "payments"},
        actor: %{id: "svc-billing", authority_ref: "billing"}
    }

    assert {:ok, %{status: :cancelled}} =
             Loom.Testing.await_status(i, billing, callee, :cancelled, timeout: 5_000)
  end
end
