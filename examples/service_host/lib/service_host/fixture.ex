defmodule ServiceHost.Fixture do
  @moduledoc "Deterministic fixture authority only. No shell, model, product write or production grants."
  def operations do
    Map.new(["fixture.draft", "fixture.review"], fn name ->
      {{name, "1"},
       %{module: __MODULE__, options: %{}, dispatch: :remote, effect: :idempotent_mutation}}
    end)
  end

  def workflows do
    definition = Loom.Testing.fixture()
    definition = %{definition | steps: Enum.take(definition.steps, 2)}
    definition = put_in(definition, [:limits, :max_duration_ms], 600_000)

    Map.new(["fixture-code", "fixture-text"], fn name ->
      {{name, "1"}, %{definition | name: name}}
    end)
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
      :worker_pending,
      :worker_claim,
      :worker_start,
      :worker_heartbeat,
      :worker_complete,
      :worker_status
    ]

    app_actions = [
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
