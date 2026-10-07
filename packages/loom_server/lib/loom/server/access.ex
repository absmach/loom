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
    budget: :accounting,
    set_budget: :accounting,
    budget_result: :accounting,
    correct_usage: :accounting,
    report_attempt: :reporter
  }

  def valid?(principal) do
    roles = Map.get(principal, :roles, [:application])

    is_list(roles) and roles != [] and Enum.all?(roles, &(&1 in @roles)) and
      (:worker not in roles or roles == [:worker])
  end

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
        ~w(status policy_get policy_set archive_prepare archive_prune retention_candidates restore_status restore_begin restore_reconcile restore_open restore_preview restore_settle scope_status scope_retire scope_expire service_status service_configure archive_gc_preview archive_gc_prune),
      else: []
    ) ++
      if(:operator in roles or :application in roles, do: ~w(archive_read archive_list), else: []) ++
      if(:accounting in roles,
        do:
          ~w(import_open import_chunk import_preview import_activate history_correct history_list),
        else: []
      )
  end

  def capabilities(principal) do
    methods =
      ~w(activity aggregate attempt attempts attention budget budget_result bulk_cancel bulk_result bulk_retry cancel cancel_effect cancel_retry capacity capacity_result child_runs correct_usage create_schedule decide_gate event_feed events executors get history list measurements outstanding_capacity outstanding_capacity_result reconcile report_attempt resources resume retry schedule schedule_history schedule_result schedule_retry scheduled_runs schedules sessions set_budget set_capacity set_outstanding_capacity set_schedule signal spans submit submit_child subscribe subscribe_activity telemetry trigger_schedule)a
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
            ~w(runtime_prepare runtime_bound runtime_stopped runtime_status reserve_usage capture_usage usage_status presence discover pending claim start heartbeat complete status),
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
