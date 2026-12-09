# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule ServiceHost.Fixture do
  @moduledoc "Deterministic fixture authority only. No shell, model, product write or production grants."
  def operations do
    Map.new(["fixture.draft", "fixture.review", "fixture.generate", "fixture.verify"], fn name ->
      {{name, "1"},
       %{
         module: __MODULE__,
         options: %{},
         dispatch: :remote,
         effect: :idempotent_mutation,
         reserve_microunits: if(name in ["fixture.generate", "fixture.verify"], do: 10, else: 0)
       }}
    end)
  end

  def workflows do
    definition = Loom.Testing.fixture()
    definition = %{definition | steps: Enum.take(definition.steps, 2)}
    definition = put_in(definition, [:limits, :max_duration_ms], 600_000)

    simple =
      Map.new(["fixture-code", "fixture-text"], fn name ->
        {{name, "1"}, %{definition | name: name}}
      end)

    base = %{
      definition
      | steps: [],
        limits:
          Map.merge(definition.limits, %{max_steps: 32, max_cost_microunits: 100, max_tokens: 100})
    }

    child =
      Loom.Workflow.loop(
        base,
        "repair",
        %{operation: "fixture.generate", operation_version: "1", input: %{}},
        %{operation: "fixture.verify", operation_version: "1", input: %{}},
        max_iterations: 3
      )

    integrated =
      %{base | name: "fixture-integrated"}
      |> Loom.Workflow.child("child", child, %{"mode" => "integrated", "pause_loop" => true})
      |> Loom.Workflow.wait("review", "reviewed", 120_000, ["child"])
      |> Loom.Workflow.gate("approve", "fixture-approval-v1", dependencies: ["review"])
      |> Loom.Workflow.operation("publish", "fixture.draft", "1", dependencies: ["approve"])

    Map.put(simple, {"fixture-integrated", "1"}, integrated)
  end

  def principal(role),
    do: {:ok, %{context: context(role), workflows: Map.keys(workflows()), roles: [role]}}

  def context(role),
    do: %{
      schema_version: 1,
      scope: %{application: "fixture", tenant: "fixture", resource: "runs"},
      actor: %{id: Atom.to_string(role), authority_ref: "fixture-v1"}
    }

  def authorize(action, context, resource, _) do
    worker_actions = [
      :worker_discover,
      :worker_presence,
      :reserve_usage,
      :capture_usage,
      :usage_status,
      :worker_pending,
      :worker_claim,
      :worker_start,
      :worker_heartbeat,
      :worker_complete,
      :worker_status
    ]

    app_actions = [
      :lifecycle_admin,
      :observe_workers,
      :child_start,
      :signal,
      :gate_decision,
      :repair,
      :settle_usage,
      :observe_worker,
      :reattach,
      :submit,
      :read,
      :execute,
      :complete,
      :reconcile,
      :reconcile_complete,
      :resume,
      :cancel
    ]

    permitted =
      (context == context(:worker) and action in worker_actions) or
        (context == context(:application) and action in app_actions)

    verified =
      if action in [:complete, :reconcile_complete],
        do: match?(%{result: %{receipt_ref: "fixture:" <> _}}, resource),
        else: true

    if permitted and verified, do: :allow, else: :deny
  end
end
