# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Access do
  @moduledoc """
  Additional service role checks for sensitive routes. Roles are supplied only by
  the trusted credential resolver. Native action authorization still applies.
  """
  @roles [:application, :operator, :accounting, :reporter, :worker]
  @restricted %{
    pools: :operator,
    capacity: :operator,
    set_capacity: :operator,
    capacity_result: :operator,
    outstanding_capacity: :operator,
    set_outstanding_capacity: :operator,
    outstanding_capacity_result: :operator,
    telemetry: :operator,
    definition_pause: :operator,
    set_definition_pause: :operator,
    deploy: :operator,
    retire: :operator,
    worker_build: :operator,
    set_worker_build: :operator,
    worker_build_result: :operator,
    set_rate_limit: :operator,
    rate_limit_result: :operator,
    set_circuit_breaker: :operator,
    recover_build: :operator,
    circuit_breaker_result: :operator,
    budget: :accounting,
    set_budget: :accounting,
    budget_result: :accounting,
    correct_usage: :accounting,
    report_attempt: :reporter
  }

  def valid?(principal) do
    roles = Map.get(principal, :roles, [:application])

    is_list(roles) and roles != [] and Enum.all?(roles, &(&1 in @roles)) and
      (:worker not in roles or roles == [:worker]) and scopes_valid?(principal, roles)
  end

  @max_scopes 64

  # Optional for worker principals only: further exact scopes the same credential may serve.
  defp scopes_valid?(principal, roles) do
    case Map.fetch(principal, :scopes) do
      :error ->
        true

      {:ok, scopes} ->
        roles == [:worker] and is_list(scopes) and length(scopes) in 1..@max_scopes and
          Enum.all?(scopes, &scope?/1) and length(Enum.uniq(scopes)) == length(scopes)
    end
  end

  @doc "An exact scope: application, tenant and resource identifiers, nothing else."
  def scope?(%{application: a, tenant: t, resource: r} = scope) when map_size(scope) == 3,
    do: Enum.all?([a, t, r], &(is_binary(&1) and byte_size(&1) in 1..256 and String.valid?(&1)))

  def scope?(_), do: false

  @doc "Every exact scope a principal may act in: its context scope first, then any granted `scopes`."
  def scopes(principal),
    do: Enum.uniq([principal.context.scope | Map.get(principal, :scopes, [])])

  def multi_scope?(principal), do: length(scopes(principal)) > 1

  @doc """
  The context for one worker call. Without a requested scope it is the credential's own context;
  a requested scope must be one the credential was granted. The actor never changes.
  """
  def scoped_context(principal, nil), do: {:ok, principal.context}

  def scoped_context(principal, %{"application" => a, "tenant" => t, "resource" => r} = requested)
      when map_size(requested) == 3 do
    scope = %{application: a, tenant: t, resource: r}

    if scope?(scope) and scope in scopes(principal),
      do: {:ok, %{principal.context | scope: scope}},
      else: {:error, %{code: :forbidden}}
  end

  def scoped_context(_, _), do: {:error, %{code: :invalid_request}}

  def allowed?(principal, method) do
    case @restricted[method] do
      nil -> not worker?(principal)
      role -> role in Map.get(principal, :roles, [:application])
    end
  end

  def worker?(principal), do: Map.get(principal, :roles, []) == [:worker]

  def check(principal, method) do
    if allowed?(principal, method), do: :ok, else: {:error, %{code: :forbidden}}
  end

  defp lifecycle_methods(principal) do
    roles = Map.get(principal, :roles, [:application])

    if(:operator in roles,
      do:
        ~w(status policy_get policy_set archive_prepare archive_prune retention_candidates restore_status restore_begin restore_reconcile restore_open restore_preview restore_settle scope_status scope_retire scope_expire service_status service_configure archive_gc_preview archive_gc_prune retention_expire),
      else: []
    ) ++
      if(:operator in roles or :application in roles, do: ~w(archive_read archive_list), else: []) ++
      if(:accounting in roles,
        do:
          ~w(import_open import_chunk import_preview import_activate history_correct history_list),
        else: []
      )
  end

  @doc "What a credential can call. `deployments`: whether the server takes deployments."
  def capabilities(principal, deployments \\ false) do
    methods =
      ~w(activity aggregate answer attempt attempts attention backfill_schedule budget budget_result bulk_cancel bulk_preview bulk_result bulk_retry bulk_select cancel cancel_effect cancel_retry capacity capacity_result child_runs circuit_breaker_result circuit_breakers clear_step_cache complete_waitpoint correct_usage create_event_trigger create_read_token create_schedule decide_gate definition_pause delete_memory event_feed event_trigger event_triggers events executors fork get get_memory history journal list list_memory measurements message_with_start outstanding_capacity outstanding_capacity_result pause publish_event put_memory query rate_limit_result rate_limits reconcile recover_build replay replay_check replay_step report_attempt reschedule_timer resolve_step resources resume retry rewind schedule schedule_history schedule_result schedule_retry scheduled_runs schedules score_run score_summary send_message send_request sessions set_breakpoints set_budget set_capacity set_circuit_breaker set_definition_pause set_event_trigger set_outstanding_capacity set_rate_limit set_schedule set_worker_build signal spans stream submit submit_child submit_many subscribe subscribe_activity telemetry trigger_schedule unpause update_metadata worker_build worker_build_result)a
      |> Enum.filter(&allowed?(principal, &1))

    %{
      schema_version: 1,
      api_version: "1",
      authoring_methods:
        if(worker?(principal), do: [], else: ["schema", "catalogue", "validate"]),
      methods: methods,
      worker_methods:
        if(worker?(principal),
          do:
            ~w(runtime_prepare runtime_bound runtime_stopped runtime_status reserve_usage capture_usage usage_status presence discover pending claim start heartbeat complete status journal_begin journal_commit stream_emit metadata queries query_answer),
          else: []
        ),
      deployment_methods:
        if(deployments and not worker?(principal),
          do:
            ["list", "get"] ++
              for(m <- [:deploy, :retire], allowed?(principal, m), do: to_string(m)),
          else: []
        ),
      fleet_methods: if(worker?(principal), do: [], else: ["inventory"]),
      pool_methods:
        if(:operator in Map.get(principal, :roles, []), do: ["get", "configure"], else: []),
      lifecycle_methods: lifecycle_methods(principal),
      lease_methods:
        if(worker?(principal), do: [], else: ["get", "prepare", "activate", "release"]),
      features: [
        "service_admission",
        "active_checkpoint_settlement",
        "retired_namespaces",
        "archive_gc",
        "rolling_retention",
        "storage_lifecycle",
        "historical_accounting",
        "controlled_restore",
        "named_pools",
        "runtime_bindings",
        "schedule_overlap_policy",
        "session_correlation",
        "event_type_filters",
        "sse_pages",
        "activity_sse_pages",
        "bounded_loops",
        "named_waits",
        "child_orchestration",
        "stable_call_usage",
        "resource_fencing",
        "worker_presence",
        "optional_tracing"
      ],
      scope_mode: "credential",
      authorization: "native_policy_required"
    }
  end
end
