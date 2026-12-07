defmodule DashboardHost.Policy do
  @behaviour Loom.Authorization
  def authorize(action, %{actor: %{authority_ref: "compose-worker"}} = context, resource, _) do
    DashboardHost.Service.authorize_worker(action, context, resource)
  end

  def authorize(action, %{actor: %{authority_ref: "compose-app"}} = context, resource, _) do
    DashboardHost.Service.authorize_app(action, context, resource)
  end

  def authorize(
        action,
        %{
          scope: %{application: "dashboard-demo", tenant: "demo"},
          actor: %{authority_ref: grant}
        } = context,
        resource,
        _
      )
      when grant in ["fixture-grant", "fixture-sandbox-grant"] do
    cond do
      not member_authorized?(action, context) ->
        :deny

      action in [
        :observe_authoring,
        :observe_operation,
        :observe_resources,
        :observe_service,
        :observe_workflow_definition,
        :observe_sandbox
      ] and
          not Application.get_env(:dashboard_host, :allow_resources, true) ->
        :deny

      action == :correlate_session ->
        if resource.session.namespace == "demo.conversation", do: :allow, else: :deny

      action == :observe_telemetry and
          not Application.get_env(:dashboard_host, :allow_telemetry, true) ->
        :deny

      action in [:observe_executors, :observe_executor] and
          not Application.get_env(:dashboard_host, :allow_executors, true) ->
        :deny

      action == :observe_capacity and
          not Application.get_env(:dashboard_host, :allow_capacity, true) ->
        :deny

      action == :observe_budget and
          not Application.get_env(:dashboard_host, :allow_budget, true) ->
        :deny

      action in [:list_schedules, :read_schedule] and
          not Application.get_env(:dashboard_host, :allow_schedule_reads, true) ->
        :deny

      action == :run_schedule and
          not Application.get_env(:dashboard_host, :allow_schedule_runs, true) ->
        :deny

      action in [:read, :list, :read_bulk] and
          not Application.get_env(:dashboard_host, :allow_reads, true) ->
        :deny

      action in [
        :manage_schedules,
        :trigger_schedule,
        :manage_budget,
        :manage_capacity,
        :manage_outstanding_capacity,
        :bulk_cancel,
        :bulk_retry,
        :gate_decision,
        :cancel,
        :reconcile,
        :reconcile_complete,
        :repair,
        :resume,
        :retry,
        :schedule_retry,
        :cancel_retry,
        :cancel_effect,
        :cancel_effect_complete,
        :submit_operation,
        :submit_complete,
        :report_attempt,
        :settle_usage
      ] and
          not Application.get_env(:dashboard_host, :allow_native_actions, true) ->
        :deny

      # The evidence rules below are the samples'. A mounted workflow's operations
      # have no fixture to check against: the member's role decides.
      DashboardHost.Service.folder_operation?(resource) ->
        :allow

      action == :repair ->
        %{envelope: envelope, result: result} = resource.evidence

        valid =
          (envelope.operation == "fixture.repair_assess" and
             DashboardHost.RepairOperation.valid?(envelope, result)) or
            (envelope.operation == "authoring.verify" and
               DashboardHost.Service.authoring_result_valid?(envelope, result))

        if valid, do: :allow, else: :deny

      action in [:retry, :schedule_retry] ->
        original = Map.drop(resource, [:result, :command, :definition])
        expected = DashboardHost.Operation.recovery_evidence(original)

        if match?(%{outcome: :safely_retryable}, expected) and expected == resource.result,
          do: :allow,
          else: :deny

      action == :settle_usage ->
        expected =
          case resource.operation do
            op when op in ["fixture.repair_assess", "fixture.repair_apply"] ->
              if DashboardHost.RepairOperation.valid?(
                   Map.delete(resource, :result),
                   resource.result
                 ),
                 do: resource.result

            "fixture.remote" ->
              DashboardHost.RemoteOperation.evidence(resource)

            "fixture.effect" ->
              if resource.result.outcome == :safely_retryable,
                do: DashboardHost.Operation.recovery_evidence(resource),
                else:
                  DashboardHost.Operation.with_usage(
                    resource,
                    DashboardHost.EffectReceipts.lookup(resource)
                  )

            _ ->
              nil
          end

        free =
          resource.operation in ["fixture.draft", "fixture.review"] and
            resource.result[:usage_microunits] == 0 and
            resource.result[:receipt_ref] == "fixture-free-usage"

        if free or (expected != nil and expected == resource.result), do: :allow, else: :deny

      action == :gate_decision ->
        if resource.command.receipt_ref == receipt(context, resource.command),
          do: :allow,
          else: :deny

      action == :reconcile_complete and resource[:operation] == "fixture.repair_assess" ->
        if DashboardHost.RepairOperation.valid?(Map.delete(resource, :result), resource.result),
          do: :allow,
          else: :deny

      action in [:submit_complete, :reconcile_complete, :cancel_effect_complete] and
          resource[:operation] == "fixture.remote" ->
        unknown =
          resource.result.outcome == :uncertain and
            not Map.has_key?(resource.result, :remote_ref) and
            not Map.has_key?(resource.result, :receipt_ref)

        if unknown or
             resource.result == DashboardHost.RemoteOperation.evidence(resource) or
             (action == :submit_complete and
                resource.result == DashboardHost.EffectReceipts.submission(resource)),
           do: :allow,
           else: :deny

      action in [:reconcile_complete, :cancel_effect_complete] or
          (action == :complete and resource[:operation] == "fixture.effect") ->
        if resource.result.outcome == :uncertain or
             resource.result ==
               DashboardHost.Operation.recovery_evidence(resource) or
             resource.result ==
               DashboardHost.Operation.with_usage(
                 resource,
                 DashboardHost.EffectReceipts.lookup(resource)
               ) or
             (action == :complete and
                resource.result == DashboardHost.EffectReceipts.lookup(resource)),
           do: :allow,
           else: :deny

      true ->
        :allow
    end
  end

  def authorize(_, _, _, _), do: :deny

  defp member_authorized?(action, context) do
    workspace =
      cond do
        context.actor.authority_ref == "fixture-sandbox-grant" -> "sandbox"
        context.scope.resource == "review" -> "review"
        true -> "studio"
      end

    role = DashboardHost.Administration.role(workspace, context.actor.id)

    reads = [
      :read,
      :list,
      :read_bulk,
      :observe_authoring,
      :observe_operation,
      :observe_resources,
      :observe_service,
      :observe_workflow_definition,
      :observe_sandbox,
      :observe_telemetry,
      :observe_executors,
      :observe_executor,
      :observe_capacity,
      :observe_budget,
      :list_schedules,
      :read_schedule,
      :correlate_session
    ]

    owner_actions = [:manage_budget, :manage_capacity, :manage_outstanding_capacity]

    role == "owner" or (role == "operator" and action not in owner_actions) or
      (role == "viewer" and action in reads)
  end

  # A deterministic fixture receipt bound to actor, scope and every command field.
  # PostgreSQL previews retain this authority in a private signing-key file.
  # Production hosts still own their identity and permission system.
  def receipt(context, command) do
    data = :erlang.term_to_binary({context, Map.delete(command, :receipt_ref)}, [:deterministic])

    :crypto.mac(:hmac, :sha256, Application.fetch_env!(:dashboard_host, :receipt_key), data)
    |> Base.encode16(case: :lower)
  end
end
