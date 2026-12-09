# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Live do
  # Mounts are not logged: the host's session may carry a credential.
  use Phoenix.LiveView, layout: false, log: false
  import Loom.Dashboard.Components

  alias Loom.Dashboard.{
    Access,
    Administration,
    Actions,
    Approvals,
    Artifacts,
    Attention,
    Budget,
    Discovery,
    Bulk,
    Capacity,
    Graph,
    EvaluationComparison,
    Inspection,
    OutstandingCapacity,
    Overview,
    Resources,
    RunsView,
    RunPreferences,
    RunListing,
    RunNavigation,
    Sessions,
    Schedules
  }

  @statuses ~w(running waiting_for_approval paused cancelling completed failed rejected cancelled suspended)

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Process.send_after(self(), :refresh, 1000)

    {:ok,
     assign(socket,
       page_title: "Loom · Runs",
       collection_options: Loom.Dashboard.QueryOptions.read(),
       access: nil,
       attention: nil,
       discovery: nil,
       administration: nil,
       lifecycle: nil,
       operations: nil,
       operations_pending: nil,
       operations_notice: nil,
       admin_pending: nil,
       admin_notice: nil,
       overview_attention_error: nil,
       overview_health: nil,
       sessions: nil,
       navigation: nil,
       error: nil,
       actions: [],
       pending_action: nil,
       action_notice: nil,
       bulk: Bulk.empty(),
       search_bulk: Loom.Dashboard.SearchBulk.empty(),
       capacity: Capacity.empty(),
       outstanding: OutstandingCapacity.empty(),
       budget: Budget.empty(),
       schedules: Schedules.empty(),
       schedule_capabilities: [],
       bulk_enabled: false,
       bulk_selectable: [],
       runs: [],
       collection_key: nil,
       pending_results: 0,
       available_columns: [],
       columns: [],
       preference_scope: nil,
       aggregate: nil,
       cohort_error: nil,
       history: nil,
       history_error: nil,
       resources: nil,
       executor_inventory: nil,
       telemetry: nil,
       run: nil,
       failure_event: nil,
       events: [],
       subscription: nil,
       params: %{},
       selected: nil,
       evidence: nil,
       evidence_error: nil,
       activity: nil,
       artifacts: nil,
       inspection: nil,
       approvals: nil,
       measurements: nil,
       timeline: nil,
       spans: nil,
       journal: nil,
       graph: nil,
       next_cursor: "",
       has_more: false,
       event_cursor: 0,
       event_history: nil,
       event_cursor_reset: false,
       event_more: false
     )}
  end

  @impl true
  def handle_params(params, _, socket) do
    # An old Runs link with view=execution opens Capacity and limits with its
    # cohort. A patch (same LiveView and session) keeps what the operator has in
    # progress there, such as a draft or a frozen preview, as the back link does.
    if socket.assigns.live_action == :index and RunsView.resolve(params) == "execution" do
      {:noreply,
       push_patch(socket,
         to:
           Resources.execution_path(
             socket.assigns.base_path,
             Map.put(params, "resource_tab", "capacity")
           )
       )}
    else
      apply_params(params, socket)
    end
  end

  defp apply_params(params, socket) do
    socket =
      if socket.assigns.admin_pending &&
           socket.assigns.admin_pending.section != socket.assigns.live_action,
         do: assign(socket, admin_pending: nil, admin_notice: nil),
         else: socket

    params =
      if socket.assigns.live_action == :overview,
        do: Map.take(params, ~w(workspace from to)),
        else: params

    socket =
      if socket.assigns.params["workspace"] != params["workspace"],
        do: clear(socket, %{code: :forbidden}),
        else: stop_subscription(socket)

    socket =
      if socket.assigns.live_action != :index or
           ((socket.assigns.params["batch"] || "") != text(params["batch"], 256) and
              (is_nil(socket.assigns.bulk.command) or
                 socket.assigns.bulk.command.command_id != text(params["batch"], 256))),
         do: Bulk.reset(socket),
         else: socket

    socket =
      if socket.assigns.live_action not in [:index, :execution] or
           ((socket.assigns.params["capacity"] || "") != text(params["capacity"], 256) and
              (is_nil(socket.assigns.capacity.command) or
                 socket.assigns.capacity.command.command_id != text(params["capacity"], 256))),
         do: Capacity.reset(socket),
         else: socket

    socket =
      if socket.assigns.live_action not in [:index, :execution] or
           ((socket.assigns.params["outstanding"] || "") != text(params["outstanding"], 256) and
              (is_nil(socket.assigns.outstanding.command) or
                 socket.assigns.outstanding.command.command_id != text(params["outstanding"], 256))),
         do: OutstandingCapacity.reset(socket),
         else: socket

    socket =
      if socket.assigns.live_action not in [:index, :execution] or
           ((socket.assigns.params["budget"] || "") != text(params["budget"], 256) and
              (is_nil(socket.assigns.budget.command) or
                 socket.assigns.budget.command.command_id != text(params["budget"], 256))),
         do: Budget.reset(socket),
         else: socket

    socket = Schedules.params(socket, params)

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    context = RunNavigation.context(Map.put(params, "workspace", workspace_param(params)))

    params = %{
      "tab" => if(socket.assigns.live_action == :show, do: RunNavigation.tab(params)),
      "execution_view" => if(params["execution_view"] == "timeline", do: "timeline"),
      "timeline_cursor" => text(params["timeline_cursor"], 1024),
      "measurement_cursor" => text(params["measurement_cursor"], 1024),
      "usage_cursor" => text(params["usage_cursor"], 1024),
      "wait" => text(params["wait"], 256),
      "timeline_zoom" =>
        if(params["timeline_zoom"] in ["2", "4", "8"], do: params["timeline_zoom"]),
      "history" =>
        if(
          params["history"] == "1" or params["tab"] == "history" or
            cursor(params["event_after"]) > 0,
          do: "1",
          else: ""
        ),
      "pane" =>
        if(socket.assigns.live_action == :show,
          do:
            if(params["pane"] in ["graph", "inspector"],
              do: params["pane"],
              else: if(params["step"] in [nil, ""], do: "graph", else: "inspector")
            )
        ),
      "return_session" => if(params["return_session"] == "1", do: "1", else: ""),
      "session_namespace" => text(params["session_namespace"], 256),
      "session_id" => text(params["session_id"], 256),
      "session_cursor" => text(params["session_cursor"], 1024),
      "sessions_cursor" => text(params["sessions_cursor"], 1024),
      "return_inbox" => if(params["return_inbox"] == "1", do: "1", else: ""),
      "issue_kind" => text(params["issue_kind"], 32),
      "attention_cursor" => text(params["attention_cursor"], 1024),
      "discovery_cursor" => text(params["discovery_cursor"], 1024),
      "discovery_q" => text(params["discovery_q"], 256),
      "discovery_type" => text(params["discovery_type"], 256),
      "workspace" => workspace_param(params),
      "view" =>
        if(socket.assigns.live_action == :overview,
          do: "metrics",
          else: if(socket.assigns.live_action == :index, do: RunsView.resolve(params))
        ),
      "resource_tab" => if(socket.assigns.live_action == :execution, do: Resources.tab(params)),
      "settings_tab" =>
        if(socket.assigns.live_action == :settings,
          do: Loom.Dashboard.Settings.selected(params)
        ),
      "columns" => Map.get(params, "columns"),
      "batch" => text(params["batch"], 256),
      "capacity" => text(params["capacity"], 256),
      "outstanding" => text(params["outstanding"], 256),
      "budget" => text(params["budget"], 256),
      "schedule" => text(params["schedule"], 256),
      "schedule_after" => text(params["schedule_after"], 256),
      "schedule_request" => text(params["schedule_request"], 256),
      "occurrence_after" =>
        if(params["occurrence_after"] in [nil, ""],
          do: "",
          else: to_string(cursor(params["occurrence_after"]))
        ),
      "from" => time_param(params["from"], DateTime.add(now, -86_400)),
      "to" => time_param(params["to"], DateTime.add(now, 1)),
      "q" => text(params["q"], 64),
      "status" => valid_status(params["status"]),
      "after" => text(params["after"], 256),
      "cursor" => text(params["cursor"], 1024),
      "event_after" => cursor(params["event_after"]),
      "approval_after" => cursor(params["approval_after"]),
      "decision" => decision_param(params["decision"]),
      "step" => selection_param(params["step"]),
      "attempt" => selection_param(params["attempt"]),
      "span" => selection_param(params["span"]),
      "compare_step" => selection_param(params["compare_step"]),
      "compare_attempt" => selection_param(params["compare_attempt"]),
      "log_q" => text(params["log_q"], 128),
      "activity_q" => text(params["activity_q"], 128),
      "activity_level" => activity_level(params["activity_level"]),
      "activity_paused" => if(params["activity_paused"] == "1", do: "1", else: ""),
      "id" => params["id"]
    }

    {:noreply,
     socket
     |> assign(
       params: Map.merge(params, context),
       action_notice:
         if(socket.assigns.params["id"] == params["id"], do: socket.assigns.action_notice)
     )
     |> refresh()
     |> retain_confirmation()
     |> subscribe()}
  end

  # Presentation navigation may retain a reviewed command, but never rebind it.
  # Submission still resolves authority and validates the recorded revision.
  defp retain_confirmation(%{assigns: %{pending_action: nil}} = socket), do: socket

  defp retain_confirmation(socket) do
    if socket.assigns.live_action == :show and
         RunNavigation.same_target?(socket.assigns.pending_action, socket.assigns),
       do: socket,
       else: assign(socket, pending_action: nil, action_notice: nil)
  end

  @impl true
  def handle_event("reveal_fragment", %{"fragment" => fragment}, socket)
      when not is_nil(socket.assigns.run) do
    case RunNavigation.fragment_tab(fragment) do
      nil ->
        {:noreply, socket}

      tab ->
        params =
          RunNavigation.selected(
            socket.assigns.params,
            socket.assigns.selected,
            socket.assigns.evidence
          )
          |> Map.put("tab", tab)
          |> Map.put(
            "history",
            if(String.starts_with?(fragment, "#event-"),
              do: "1",
              else: socket.assigns.params["history"]
            )
          )
          |> Map.put("pane", if(fragment == "#workflow-graph", do: "graph", else: "inspector"))

        params =
          case Regex.run(~r/^#event-([0-9]{1,15})$/, fragment) do
            [_, sequence] ->
              Map.put(params, "event_after", max(0, String.to_integer(sequence) - 1))

            _ ->
              params
          end

        {:noreply,
         push_patch(socket,
           to:
             run_path(socket.assigns.base_path, socket.assigns.run.workflow_id, params) <>
               "#" <>
               URI.encode(String.trim_leading(fragment, "#"), &URI.char_unreserved?/1),
           replace: true
         )}
    end
  end

  def handle_event("refresh_runs", _, socket) do
    {:noreply, socket |> assign(collection_key: nil) |> refresh()}
  end

  def handle_event(
        "run_columns",
        %{"columns" => selected},
        %{assigns: %{live_action: :index, error: nil}} = socket
      ) do
    selected = if is_map(selected), do: Map.keys(selected), else: []

    columns =
      RunPreferences.columns(
        Enum.join(Enum.filter(selected, &is_binary/1), ","),
        socket.assigns.available_columns
      )

    params = Map.put(socket.assigns.params, "columns", RunPreferences.encode(columns))
    {:noreply, push_patch(socket, to: path(socket.assigns.base_path, params))}
  end

  def handle_event("apply_run_view", %{"scope" => scope, "params" => saved}, socket)
      when is_map(saved) do
    if socket.assigns.live_action == :index and is_nil(socket.assigns.error) and
         scope == socket.assigns.preference_scope do
      params =
        RunPreferences.portable(saved, socket.assigns.available_columns)
        |> Map.merge(Map.take(socket.assigns.params, ["workspace"]))

      {:noreply, push_patch(socket, to: path(socket.assigns.base_path, params))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("filter", %{"filters" => filters}, socket) when is_map(filters) do
    params = %{
      "workspace" => socket.assigns.params["workspace"],
      "view" => socket.assigns.params["view"],
      "columns" => socket.assigns.params["columns"],
      "batch" => socket.assigns.params["batch"],
      "capacity" => socket.assigns.params["capacity"],
      "outstanding" => socket.assigns.params["outstanding"],
      "budget" => socket.assigns.params["budget"],
      "q" => text(filters["q"], 64),
      "status" => valid_status(filters["status"]),
      "from" => text(filters["from"] || socket.assigns.params["from"], 32),
      "to" => text(filters["to"] || socket.assigns.params["to"], 32)
    }

    {:noreply, push_patch(socket, to: path(socket.assigns.base_path, params))}
  end

  def handle_event("compare_evaluation", %{"baseline" => value}, socket) do
    with %{workflow_id: id} <- socket.assigns.run,
         %{attempt_id: attempt} <- socket.assigns.evidence,
         {:ok, [step, baseline]} <- decode_baseline(value),
         true <- is_binary(step) and is_binary(baseline) do
      step = text(step, 256)
      baseline = text(baseline, 256)

      # LiveView restores forms on reconnect. An unchanged selection must not
      # replace approval or other inspection bookmarks with the default attempt.
      if step == socket.assigns.params["compare_step"] and
           baseline == socket.assigns.params["compare_attempt"] do
        {:noreply, socket}
      else
        params =
          socket.assigns.params
          |> Map.drop(["id", "q", "status", "after", "cursor", "from", "to"])
          |> Map.put("attempt", attempt)
          |> Map.put("step", socket.assigns.selected.id)
          |> Map.put("compare_step", step)
          |> Map.put("compare_attempt", baseline)

        {:noreply, push_patch(socket, to: run_path(socket.assigns.base_path, id, params))}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("discovery_filter", %{"filters" => fields}, socket) do
    if socket.assigns.live_action in [:events, :scheduled] do
      params =
        socket.assigns.params
        |> Map.take(~w(workspace))
        |> Map.put("discovery_q", text(fields["q"], 256))
        |> Map.put("discovery_type", text(fields["type"], 256))

      {:noreply,
       push_patch(socket,
         to: Discovery.path(socket.assigns.base_path, socket.assigns.live_action, params)
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_event("admin_preview", %{"admin" => fields}, socket) do
    {:noreply, Administration.preview(socket, fields)}
  end

  def handle_event("operations_preview", %{"operation" => fields}, socket),
    do: {:noreply, Loom.Dashboard.Operations.preview(socket, fields)}

  def handle_event("operations_confirm", _, socket),
    do: {:noreply, Loom.Dashboard.Operations.confirm(socket)}

  def handle_event("operations_cancel", _, socket),
    do: {:noreply, assign(socket, operations_pending: nil)}

  def handle_event("admin_confirm", _, socket), do: {:noreply, Administration.confirm(socket)}
  def handle_event("admin_cancel", _, socket), do: {:noreply, assign(socket, admin_pending: nil)}

  def handle_event("switch_workspace", %{"workspace" => target}, socket) do
    # URL processing rechecks the current catalog and discards old run selections.
    target = if is_binary(target) and byte_size(target) in 1..64, do: target, else: "invalid!"
    socket = clear(socket, %{code: :forbidden})

    destination =
      case socket.assigns.live_action do
        :storage ->
          path(String.trim_trailing(socket.assigns.base_path, "/") <> "/storage", %{
            "workspace" => target
          })

        action when action in [:settings, :organization, :webhooks] ->
          Administration.path(socket.assigns.base_path, action, %{"workspace" => target})

        action when action in [:events, :scheduled] ->
          Discovery.path(socket.assigns.base_path, action, %{"workspace" => target})

        :overview ->
          Overview.path(socket.assigns.base_path, %{"workspace" => target})

        :workflows ->
          Resources.workflow_path(socket.assigns.base_path, %{"workspace" => target})

        :execution ->
          Resources.execution_path(socket.assigns.base_path, %{"workspace" => target})

        :sessions ->
          Sessions.path(socket.assigns.base_path, %{"workspace" => target})

        :schedules ->
          Schedules.path(socket.assigns.base_path, %{"workspace" => target})

        :attention ->
          Attention.path(socket.assigns.base_path, %{"workspace" => target})

        _ ->
          path(socket.assigns.base_path, %{"workspace" => target})
      end

    {:noreply, push_patch(socket, to: destination)}
  end

  def handle_event("filter_range", %{"range" => range}, socket) when is_map(range) do
    params =
      socket.assigns.params
      |> Map.take([
        "workspace",
        "view",
        "columns",
        "batch",
        "capacity",
        "outstanding",
        "budget",
        "q",
        "status"
      ])
      |> Map.put("from", text(range["from"], 32))
      |> Map.put("to", text(range["to"], 32))

    {:noreply, push_patch(socket, to: path(socket.assigns.base_path, params))}
  end

  def handle_event("filter_logs", %{"logs" => filters}, socket)
      when is_map(filters) and not is_nil(socket.assigns.run) do
    query = text(filters["q"], 128)

    params =
      socket.assigns.params
      |> Map.drop(["id", "q", "status", "after", "cursor", "from", "to"])
      |> Map.put("log_q", query)

    if query == socket.assigns.params["log_q"] do
      {:noreply, socket}
    else
      {:noreply,
       push_patch(socket,
         to: run_path(socket.assigns.base_path, socket.assigns.run.workflow_id, params)
       )}
    end
  end

  def handle_event("filter_activity", %{"activity" => filters}, socket)
      when is_map(filters) and not is_nil(socket.assigns.evidence) do
    query = text(filters["q"], 128)
    level = activity_level(filters["level"])

    params =
      socket.assigns.params
      |> Map.drop(["id", "q", "status", "after", "cursor", "from", "to"])
      |> Map.put("activity_q", query)
      |> Map.put("activity_level", level)
      |> Map.put("step", socket.assigns.selected.id)
      |> Map.put("attempt", socket.assigns.evidence.attempt_id)

    # LiveView recovers forms on reconnect; unchanged filters must not rewrite a bookmark.
    if query == socket.assigns.params["activity_q"] and
         level == socket.assigns.params["activity_level"] do
      {:noreply, socket}
    else
      {:noreply,
       push_patch(socket,
         to: run_path(socket.assigns.base_path, socket.assigns.run.workflow_id, params)
       )}
    end
  end

  def handle_event("toggle_activity", _, %{assigns: %{activity: activity}} = socket)
      when not is_nil(activity) do
    params =
      socket.assigns.params
      |> Map.put("step", socket.assigns.selected.id)
      |> Map.put("attempt", socket.assigns.evidence.attempt_id)
      |> Map.put("activity_paused", if(activity.paused, do: "", else: "1"))

    socket =
      assign(socket, activity: %{activity | paused: !activity.paused}, params: params)
      |> refresh()

    if socket.assigns.evidence do
      params =
        socket.assigns.params
        |> Map.drop(["id", "q", "status", "after", "cursor", "from", "to"])
        |> Map.put("step", socket.assigns.selected.id)
        |> Map.put("attempt", socket.assigns.evidence.attempt_id)

      {:noreply,
       push_patch(socket,
         to: run_path(socket.assigns.base_path, socket.assigns.run.workflow_id, params)
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_event(
        "begin_action",
        %{"action" => name, "revision" => revision, "step" => step} = params,
        socket
      ) do
    action =
      Enum.find(
        [
          :approve,
          :reject,
          :cancel,
          :pause,
          :unpause,
          :rewind,
          :resolve_step,
          :reschedule_timer,
          :score_run,
          :answer,
          :reconcile,
          :cancel_effect,
          :resume,
          :retry,
          :schedule_retry,
          :cancel_retry
        ],
        &(to_string(&1) == name)
      )

    run = socket.assigns.run
    selected = socket.assigns.selected

    with true <- not is_nil(run) and not is_nil(selected),
         :ok <-
           check(revision == to_string(run.revision) and step == selected.id, :stale_revision),
         {:ok, access} <- Access.resolve(socket),
         true <- Actions.identity(access) == Actions.identity(socket.assigns.access),
         evidence <- socket.assigns.evidence,
         :ok <-
           check(
             action not in [:reconcile, :cancel_effect, :retry, :schedule_retry] or
               (evidence && params["attempt"] == evidence.attempt_id),
             :stale_revision
           ),
         true <-
           action in Actions.available(socket.assigns.resolver, access, run, selected, evidence),
         {:ok, pending} <- Actions.begin(action, run, selected, access, evidence) do
      {:noreply, assign(socket, pending_action: pending, action_notice: nil)}
    else
      {:error, error} ->
        {:noreply, action_error(socket, error)}

      _ ->
        {:noreply,
         socket
         |> assign(pending_action: nil, action_notice: Actions.error(:forbidden))
         |> refresh()}
    end
  end

  def handle_event("dismiss_action", _, socket),
    do: {:noreply, assign(socket, pending_action: nil, action_notice: nil)}

  def handle_event("confirm_action", params, %{assigns: %{pending_action: pending}} = socket)
      when not is_nil(pending) do
    with {:ok, access} <- Access.resolve(socket),
         :ok <- check(Actions.identity(access) == pending.binding, :forbidden),
         {:ok, run} <- Loom.get(access.instance, access.context, pending.command.workflow_id),
         # Pause, unpause and rewind name no revision; the others the one reviewed.
         :ok <-
           check(
             not is_nil(pending.prepared) or
               run.revision == Map.get(pending.command, :expected_revision, run.revision),
             :stale_revision
           ),
         selected <- Enum.find(run.steps, &(&1.id == pending.step_id)),
         evidence <- reconciliation_evidence(access, run, pending),
         allowed <-
           if(pending.prepared,
             do: Actions.permissions(socket.assigns.resolver, access, run),
             else: Actions.available(socket.assigns.resolver, access, run, selected, evidence)
           ),
         :ok <- check(pending.action in allowed, :forbidden),
         {:ok, command} <-
           Actions.prepare(
             socket.assigns.resolver,
             access,
             pending,
             case params do
               %{"action" => %{"input" => input}} when pending.action == :rewind -> input
               %{"action" => %{} = form} when pending.action == :resolve_step -> form
               %{"action" => %{} = form} when pending.action == :reschedule_timer -> form
               %{"action" => %{} = form} when pending.action == :score_run -> form
               %{"action" => %{"answer" => answer}} when pending.action == :answer -> answer
               %{"action" => %{"reason" => reason}} -> reason
               _ -> nil
             end
           ) do
      pending = %{pending | prepared: command}
      socket = assign(socket, pending_action: pending)

      case Actions.dispatch(access, pending.action, command) do
        {:ok, reply} ->
          notice =
            case pending.action do
              :pause ->
                "Pause requested. No new attempt starts; a running step stops at its next call."

              :unpause ->
                "Unpaused. Stopped steps resume without repeating recorded calls."

              :rewind ->
                "Rewound as a new run: #{Map.get(reply, :workflow_id)}. The original is unchanged."

              :resolve_step ->
                "Step resolved. Its dependents proceed; the run records who resolved it and why."

              :score_run ->
                "Score recorded. It counts in this workflow's averages and in a build ramp that judges it."

              :reschedule_timer ->
                "Timer moved. The step wakes or times out at the new time; the run records who moved it and why."

              :answer ->
                "Answer sent. The step goes on with it; the run records who answered."

              :schedule_retry ->
                "Retry scheduled. Authority, evidence and limits will be checked again when it is due."

              :cancel_retry ->
                "Retry schedule cancelled. No new attempt was started by this schedule."

              :retry ->
                "Retry requested. The original attempt and its costs are preserved."

              :resume ->
                "Continuation requested. Completed work is preserved."

              :approve ->
                "Approval accepted."

              :reject ->
                "Rejection accepted."

              :cancel ->
                "Cancellation requested. Active effects may still require reconciliation."

              :cancel_effect ->
                "External cancellation requested. The run stays paused while the outcome is resolved."

              :reconcile ->
                "Outcome check requested. This run remains paused."
            end

          {:noreply, socket |> assign(pending_action: nil, action_notice: notice) |> refresh()}

        {:error, error} ->
          {:noreply, action_error(socket, error)}
      end
    else
      {:error, error} -> {:noreply, action_error(socket, error)}
    end
  end

  def handle_event(event, params, socket)
      when event in [
             "outstanding_edit",
             "outstanding_change",
             "outstanding_preview",
             "outstanding_confirm",
             "outstanding_retry",
             "outstanding_clear"
           ] do
    if socket.assigns.live_action == :execution and is_nil(socket.assigns.error),
      do: {:noreply, OutstandingCapacity.event(event, params, socket)},
      else: {:noreply, socket}
  end

  def handle_event(event, params, socket)
      when event in [
             "budget_edit",
             "budget_change",
             "budget_preview",
             "budget_confirm",
             "budget_retry",
             "budget_clear"
           ] do
    if socket.assigns.live_action == :index and is_nil(socket.assigns.error),
      do: {:noreply, Budget.event(event, params, socket)},
      else: {:noreply, socket}
  end

  def handle_event(event, params, socket)
      when event in [
             "capacity_edit",
             "capacity_change",
             "capacity_preview",
             "capacity_confirm",
             "capacity_retry",
             "capacity_clear"
           ] do
    if socket.assigns.live_action == :execution and is_nil(socket.assigns.error),
      do: {:noreply, Capacity.event(event, params, socket)},
      else: {:noreply, socket}
  end

  def handle_event(event, params, socket)
      when event in [
             "bulk_operation",
             "bulk_toggle",
             "bulk_preview",
             "bulk_confirm",
             "bulk_continue",
             "bulk_clear"
           ] do
    if socket.assigns.live_action == :index and is_nil(socket.assigns.error),
      do: {:noreply, Bulk.event(event, params, socket)},
      else: {:noreply, socket}
  end

  def handle_event("search_bulk_" <> _ = event, params, socket) do
    if socket.assigns.live_action == :index and is_nil(socket.assigns.error),
      do: {:noreply, Loom.Dashboard.SearchBulk.event(event, params, socket)},
      else: {:noreply, socket}
  end

  def handle_event("schedule_" <> _ = event, params, socket) do
    if socket.assigns.live_action == :schedules and is_nil(socket.assigns.error),
      do: {:noreply, Schedules.event(event, params, socket)},
      else: {:noreply, socket}
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  @impl true
  def handle_async({:schedule, id}, outcome, socket),
    do: {:noreply, Schedules.finish(socket, id, outcome)}

  def handle_async({:outstanding, id}, outcome, socket),
    do: {:noreply, OutstandingCapacity.finish(socket, id, outcome)}

  def handle_async({:budget, id}, outcome, socket),
    do: {:noreply, Budget.finish(socket, id, outcome)}

  def handle_async({:capacity, id}, outcome, socket),
    do: {:noreply, Capacity.finish(socket, id, outcome)}

  def handle_async({:bulk, id}, outcome, socket),
    do: {:noreply, Bulk.finish(socket, id, outcome)}

  defp reconciliation_evidence(access, run, %{action: action, command: command})
       when action in [:reconcile, :cancel_effect, :retry, :schedule_retry] do
    case Loom.attempt(
           access.instance,
           access.context,
           run.workflow_id,
           command.step_id,
           command.attempt_id
         ) do
      {:ok, evidence} -> evidence
      _ -> nil
    end
  end

  defp reconciliation_evidence(_, _, _), do: nil

  defp check(true, _), do: :ok
  defp check(_, code), do: {:error, %{code: code}}

  defp action_error(socket, error) do
    code = if is_map(error), do: Map.get(error, :code), else: :forbidden

    pending =
      if code in [:unavailable, :invalid_reason], do: socket.assigns.pending_action, else: nil

    socket |> assign(pending_action: pending, action_notice: Actions.error(code)) |> refresh()
  end

  @impl true
  def handle_info(:refresh, socket) do
    Process.send_after(self(), :refresh, 1000)
    {:noreply, refresh(socket)}
  end

  def handle_info({:loom_events, pid, _events, cursor}, %{assigns: %{subscription: pid}} = socket) do
    socket = refresh(socket)
    if socket.assigns.subscription == pid, do: Loom.Subscription.ack(pid, cursor)
    {:noreply, socket}
  end

  def handle_info(
        {:loom_subscription_error, pid, %{code: code}},
        %{assigns: %{subscription: pid}} = socket
      )
      when code in [:cursor_expired, :cursor_ahead] do
    {:noreply, socket |> assign(subscription: nil) |> refresh() |> subscribe()}
  end

  def handle_info(
        {:loom_subscription_error, pid, error},
        %{assigns: %{subscription: pid}} = socket
      ),
      do: {:noreply, clear(socket, error)}

  def handle_info(_, socket), do: {:noreply, socket}

  defp refresh(socket) do
    {navigation, result} = Access.load(socket)
    socket = assign(socket, navigation: navigation)

    with {:ok, access} <- result do
      socket =
        if socket.assigns.access &&
             Actions.identity(socket.assigns.access) != Actions.identity(access),
           do: clear(socket, %{code: :forbidden}),
           else: socket

      socket =
        assign(socket,
          access: access,
          schedule_capabilities: Schedules.capabilities(socket.assigns.resolver, access)
        )

      case socket.assigns.live_action do
        :storage ->
          Loom.Dashboard.Lifecycle.load(socket, access)

        action when action in [:settings, :organization, :webhooks] ->
          assign(socket,
            administration: Administration.read(socket.assigns.resolver, access, action),
            run: nil,
            error: nil,
            page_title: "Loom · #{Administration.title(action)}"
          )

        action when action in [:events, :scheduled] ->
          Discovery.load(socket, access)

        :overview ->
          # The inbox has an independent all-dates scope and can fail separately.
          inbox = Attention.load(socket, access)

          socket
          |> load_runs(access)
          |> assign(
            attention: inbox.assigns.attention,
            overview_attention_error: inbox.assigns.error,
            overview_health: Overview.health(access),
            page_title: "Loom · Overview"
          )

        action when action in [:workflows, :execution] ->
          Resources.load(socket, access)

        :sessions ->
          Sessions.load(socket, access)

        :attention ->
          Attention.load(socket, access)

        :schedules ->
          Schedules.load(socket, access)

        :index ->
          available = RunPreferences.allowed(socket.assigns.resolver, access)
          columns = RunPreferences.columns(socket.assigns.params["columns"], available)

          socket =
            assign(socket,
              available_columns: available,
              columns: columns,
              preference_scope: RunPreferences.namespace(socket.assigns.base_path, access),
              params: Map.put(socket.assigns.params, "columns", RunPreferences.encode(columns))
            )

          socket = load_runs(socket, access)

          if socket.assigns.error,
            do: socket,
            else:
              socket
              |> load_collection_control(access, :bulk, Bulk, "all", "batch")
              |> then(fn s ->
                if s.assigns.params["view"] == "all",
                  do: Loom.Dashboard.SearchBulk.load(s, access),
                  else: Loom.Dashboard.SearchBulk.reset(s)
              end)
              |> load_collection_control(access, :capacity, Capacity, "execution", "capacity")
              |> load_collection_control(
                access,
                :outstanding,
                OutstandingCapacity,
                "execution",
                "outstanding"
              )
              |> load_collection_control(access, :budget, Budget, "usage", "budget")

        :show ->
          socket = load_run(socket, access)
          if socket.assigns.subscription, do: socket, else: subscribe(socket)
      end
    else
      {:error, %{sign_in: path} = error} ->
        socket = clear(socket, error)
        if socket.redirected, do: socket, else: redirect(socket, to: path)

      {:error, error} ->
        clear(socket, error)
    end
  end

  # Hidden controls are only refreshed while they own a draft, command, selection
  # or receipt. Their existing loaders still recheck authority and never submit.
  defp load_collection_control(socket, access, key, module, view, receipt) do
    state = socket.assigns[key]

    if socket.assigns.params["view"] == view or
         RunsView.pending_control?(state, socket.assigns.params[receipt]),
       do: module.load(socket, access),
       else: module.reset(socket)
  end

  # A bookmarked UTC interval remains fixed across polling and pagination.
  defp time_param(nil, default), do: default |> DateTime.to_iso8601() |> String.trim_trailing("Z")
  defp time_param(value, _), do: text(value, 32)

  defp parse_time(value) do
    value = if byte_size(value) == 16, do: value <> ":00", else: value

    case NaiveDateTime.from_iso8601(value) do
      {:ok, time} ->
        {:ok, time |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:millisecond)}

      _ ->
        {:error, :invalid_time_range}
    end
  end

  defp load_runs(socket, access) do
    p = socket.assigns.params
    view = p["view"]
    # Keep old ID-cursor bookmarks usable; new pages use newest-first cursors.
    paging =
      if p["after"] == "",
        do: [order: :created_desc, cursor: p["cursor"]],
        else: [after_id: p["after"]]

    opts =
      paging ++
        socket.assigns.collection_options.limits ++
        [
          search: p["q"],
          limit: socket.assigns.collection_options.page_size,
          include_execution: view == "execution" or socket.assigns.live_action == :overview,
          include_usage: view == "usage" or socket.assigns.live_action == :overview,
          include_contributors: view == "usage",
          contributor_cursor: p["usage_cursor"]
        ]

    opts =
      if p["status"] == "",
        do: opts,
        else: Keyword.put(opts, :status, Enum.find(statuses(), &(to_string(&1) == p["status"])))

    {result, history_result} =
      with {:ok, from} <- parse_time(p["from"]),
           {:ok, before} <- parse_time(p["to"]),
           true <- from < before do
        list =
          Loom.list(
            access.instance,
            access.context,
            opts ++ [created_from_unix_ms: from, created_before_unix_ms: before]
          )

        history_opts =
          Keyword.take(socket.assigns.collection_options.limits, [:scan_limit]) ++
            [
              from_unix_ms: from,
              before_unix_ms: before,
              bucket_ms: max(1, div(before - from + 23, 24)),
              search: p["q"]
            ]

        history_opts =
          if p["status"] == "",
            do: history_opts,
            else:
              Keyword.put(
                history_opts,
                :status,
                Enum.find(statuses(), &(to_string(&1) == p["status"]))
              )

        {list,
         if(view == "metrics", do: Loom.history(access.instance, access.context, history_opts))}
      else
        _ -> {{:error, %{code: :invalid_time_range}}, {:error, %{code: :invalid_time_range}}}
      end

    socket =
      case result do
        {:ok, page} ->
          key = RunListing.key(p)

          {rows, pending} =
            if view == "all" and socket.assigns.collection_key == key,
              do: RunListing.reconcile(socket.assigns.runs, page.workflows),
              else: {page.workflows, 0}

          assign(socket,
            error: nil,
            collection_key: key,
            pending_results: pending,
            runs: rows,
            aggregate: page.aggregate,
            cohort_error: nil,
            next_cursor: if(pending > 0, do: socket.assigns.next_cursor, else: page.next_cursor),
            has_more: if(pending > 0, do: socket.assigns.has_more, else: page.has_more)
          )

        {:error, %{code: code}}
        when code in [:query_limit_exceeded, :invalid_time_range, :invalid_cursor] ->
          assign(socket,
            error: nil,
            runs: [],
            aggregate: nil,
            cohort_error: code,
            collection_key: nil,
            pending_results: 0,
            next_cursor: "",
            has_more: false
          )

        {:error, error} ->
          clear(socket, error)
      end

    socket =
      if socket.assigns.error do
        socket
      else
        case history_result do
          nil -> assign(socket, history: nil, history_error: nil)
          {:ok, history} -> assign(socket, history: history, history_error: nil)
          {:error, %{code: :forbidden} = error} -> clear(socket, error)
          {:error, error} -> assign(socket, history: nil, history_error: error.code)
        end
      end

    cond do
      socket.assigns.error ->
        socket

      view != "execution" ->
        assign(socket, resources: nil, executor_inventory: nil, telemetry: nil)

      true ->
        inventory =
          case Loom.executors(access.instance, access.context) do
            {:ok, view} -> view
            {:error, error} -> %{status: error.code}
          end

        telemetry =
          case Loom.telemetry(access.instance, access.context) do
            {:ok, view} -> view
            {:error, error} -> %{status: error.code}
          end

        assign(socket, executor_inventory: inventory, telemetry: telemetry)
    end
  end

  defp load_run(socket, access) do
    p = socket.assigns.params

    with {:ok, run} <- Loom.get(access.instance, access.context, p["id"]),
         {:ok, page} <- event_page(access, p["id"], p["event_after"]),
         {:ok, approvals} <- Approvals.load(access, run, p),
         {:ok, timeline} <- Loom.Dashboard.ExecutionTimeline.load(access, run, p),
         {:ok, measurements} <-
           Loom.measurements(
             access.instance,
             access.context,
             run.workflow_id,
             Loom.Dashboard.TokenUsage.metrics(),
             include_contributors: p["tab"] == "usage",
             contributor_cursor: p["measurement_cursor"]
           ) do
      step =
        Enum.find(run.steps, &(&1.id == p["step"])) ||
          Enum.find(run.steps, &(&1.status in [:waiting_gate, :failed, :uncertain, :running])) ||
          List.first(run.steps)

      if p["step"] != "" and not Enum.any?(run.steps, &(&1.id == p["step"])) do
        clear(socket, %{code: :not_found})
      else
        assign(socket,
          error: nil,
          run: run,
          failure_event: failure_event(access, run),
          approvals: approvals,
          measurements: measurements,
          timeline: timeline,
          spans: nil,
          journal: nil,
          actions: Actions.available(socket.assigns.resolver, access, run, step),
          selected: step,
          graph: Graph.layout(run.steps),
          events: page.events,
          event_cursor: page.next_cursor,
          event_more: page.has_more,
          event_history: page.event_history,
          event_cursor_reset: Map.get(page, :cursor_reset, false),
          page_title: "Loom · #{run.name}"
        )
        |> load_evidence(access, run, step)
      end
    else
      {:error, error} -> clear(socket, error)
    end
  end

  # A bounded tail read makes the summary independent of the user's history page.
  # An absent/expired reason is unknown, never inferred from a failed step.
  defp failure_event(access, %{status: :failed} = run) do
    after_sequence = max(run.event_history.oldest_cursor, run.event_history.latest_cursor - 50)

    case Loom.events(access.instance, access.context, run.workflow_id,
           after_sequence: after_sequence,
           limit: 50
         ) do
      {:ok, page} ->
        Enum.find(Enum.reverse(page.events), fn event ->
          event.type == "workflow_stopping" and is_binary(event.data["reason"]) and
            event.data["reason"] != ""
        end)

      _ ->
        nil
    end
  end

  defp failure_event(_, _), do: nil

  defp event_page(access, id, cursor) do
    case Loom.events(access.instance, access.context, id, after_sequence: cursor, limit: 12) do
      {:error, %{code: code, oldest_cursor: oldest}}
      when code in [:cursor_expired, :cursor_ahead] ->
        # One bounded catch-up read; a subsequent race is retried by normal refresh.
        with {:ok, page} <-
               Loom.events(access.instance, access.context, id, after_sequence: oldest, limit: 12) do
          {:ok, Map.put(page, :cursor_reset, code == :cursor_ahead)}
        end

      result ->
        result
    end
  end

  defp load_evidence(socket, access, run, %{kind: :operation} = step) do
    attempt_id =
      case socket.assigns.params["attempt"] do
        "" ->
          case List.last(step.attempts) do
            nil -> nil
            attempt -> attempt.attempt_id
          end

        id ->
          id
      end

    if attempt_id do
      case Loom.attempt(access.instance, access.context, run.workflow_id, step.id, attempt_id) do
        {:ok, evidence} ->
          artifacts =
            Artifacts.list(socket.assigns.resolver, access, %{
              workflow_id: run.workflow_id,
              step_id: step.id,
              attempt_id: evidence.attempt_id
            })

          receipts =
            if socket.assigns.params["tab"] == "usage",
              do:
                Artifacts.list(
                  socket.assigns.resolver,
                  access,
                  %{
                    workflow_id: run.workflow_id,
                    step_id: step.id,
                    attempt_id: evidence.attempt_id
                  },
                  :usage_receipt_links
                )

          inspection =
            Inspection.load(socket.assigns.resolver, access, %{
              workflow_id: run.workflow_id,
              step_id: step.id,
              attempt_id: evidence.attempt_id
            })

          inspection =
            case inspection do
              %{error: false, report: report} when not is_nil(report) ->
                Map.put(
                  inspection,
                  :comparison,
                  EvaluationComparison.load(
                    socket.assigns.resolver,
                    access,
                    report,
                    socket.assigns.params
                  )
                )

              other ->
                other
            end

          # A baseline callback may revoke native access after the selected read.
          case Loom.attempt(
                 access.instance,
                 access.context,
                 run.workflow_id,
                 step.id,
                 evidence.attempt_id
               ) do
            {:ok, current_evidence} ->
              socket
              |> assign(
                inspection: inspection,
                evidence: Map.put(current_evidence, :usage_receipts, receipts),
                evidence_error: nil,
                artifacts: artifacts,
                actions: Actions.available(socket.assigns.resolver, access, run, step, evidence)
              )
              |> load_activity(access, run, step, evidence)
              |> load_spans(access, run, step, evidence)
              |> load_journal(access, run, step)

            {:error, error} ->
              clear(socket, error)
          end

        {:error, %{code: :not_found}} ->
          assign(socket,
            evidence: nil,
            evidence_error: :not_found,
            activity: nil,
            artifacts: nil,
            inspection: nil
          )

        {:error, error} ->
          clear(socket, error)
      end
    else
      assign(socket,
        evidence: nil,
        evidence_error: nil,
        activity: nil,
        artifacts: nil,
        inspection: nil
      )
    end
  end

  defp load_evidence(socket, _, _, _),
    do:
      assign(socket,
        evidence: nil,
        evidence_error: nil,
        activity: nil,
        artifacts: nil,
        inspection: nil
      )

  # Journaled steps list their recorded sub-steps. A missing or unauthorized
  # journal only hides the Calls panel; it never replaces the run view.
  defp load_journal(socket, access, run, step) do
    case Loom.journal(access.instance, access.context, run.workflow_id, step.id) do
      {:ok, %{entries: entries}} -> assign(socket, journal: entries)
      _ -> assign(socket, journal: nil)
    end
  end

  defp load_spans(%{assigns: %{error: error}} = socket, _, _, _, _) when not is_nil(error),
    do: socket

  defp load_spans(socket, access, run, step, evidence) do
    case Loom.Dashboard.SpanTimeline.load(access, run, step, evidence, socket.assigns.params) do
      {:ok, spans} -> assign(socket, spans: spans)
      {:error, error} -> clear(socket, error)
    end
  end

  defp load_activity(socket, access, run, step, evidence) do
    identity = {Actions.identity(access), run.workflow_id, step.id, evidence.attempt_id}

    activity =
      case socket.assigns.activity do
        %{identity: ^identity} = existing -> existing
        _ -> %{identity: identity, entries: [], cursor: 0, paused: false, gap: false, page: nil}
      end

    activity = %{activity | paused: socket.assigns.params["activity_paused"] == "1"}
    frozen = activity.paused and not is_nil(activity.page)

    case Loom.activity(
           access.instance,
           access.context,
           run.workflow_id,
           step.id,
           evidence.attempt_id,
           after_sequence: activity.cursor,
           limit: if(frozen, do: 1, else: 64)
         ) do
      {:ok, page} ->
        updated =
          if frozen do
            %{activity | page: page}
          else
            entries =
              (activity.entries ++ page.entries)
              |> Enum.uniq_by(& &1.sequence)
              |> Enum.sort_by(& &1.sequence)
              |> Enum.take(-64)

            %{
              activity
              | page: page,
                entries: entries,
                cursor: page.next_cursor,
                gap: activity.gap || page.gap
            }
          end

        assign(socket, activity: updated)

      {:error, error} ->
        clear(socket, error)
    end
  end

  defp subscribe(%{assigns: %{live_action: :show, error: nil, run: run, access: access}} = socket)
       when not is_nil(run) do
    if connected?(socket) and is_nil(socket.assigns.subscription) do
      case Loom.subscribe(access.instance, access.context, run.workflow_id,
             after_sequence: run.revision,
             interval: 250
           ) do
        {:ok, pid} ->
          assign(socket, subscription: pid)

        {:error, %{code: code}} when code in [:cursor_expired, :cursor_ahead] ->
          assign(socket, subscription: nil)

        {:error, error} ->
          clear(socket, error)
      end
    else
      socket
    end
  end

  defp subscribe(socket), do: socket

  defp stop_subscription(socket) do
    if socket.assigns.subscription && Process.alive?(socket.assigns.subscription),
      do: GenServer.stop(socket.assigns.subscription, :normal)

    assign(socket, subscription: nil)
  catch
    :exit, _ -> assign(socket, subscription: nil)
  end

  defp decode_baseline(""), do: {:ok, ["", ""]}

  defp decode_baseline(value) when is_binary(value) and byte_size(value) <= 4096,
    do: Jason.decode(value)

  defp decode_baseline(_), do: :error

  defp clear(socket, error) do
    socket
    |> Bulk.reset()
    |> Loom.Dashboard.SearchBulk.reset()
    |> Capacity.reset()
    |> OutstandingCapacity.reset()
    |> Budget.reset()
    |> Schedules.reset()
    |> stop_subscription()
    |> assign(
      error: Map.get(error, :code, :unavailable),
      actions: [],
      pending_action: nil,
      action_notice: nil,
      run: nil,
      attention: nil,
      overview_health: nil,
      discovery: nil,
      administration: nil,
      lifecycle: nil,
      operations: nil,
      operations_pending: nil,
      operations_notice: nil,
      admin_pending: nil,
      admin_notice: nil,
      sessions: nil,
      failure_event: nil,
      runs: [],
      collection_key: nil,
      pending_results: 0,
      preference_scope: nil,
      available_columns: [],
      columns: [],
      aggregate: nil,
      cohort_error: nil,
      history: nil,
      history_error: nil,
      resources: nil,
      executor_inventory: nil,
      telemetry: nil,
      selected: nil,
      evidence: nil,
      evidence_error: nil,
      activity: nil,
      artifacts: nil,
      inspection: nil,
      graph: nil,
      approvals: nil,
      measurements: nil,
      timeline: nil,
      events: [],
      has_more: false,
      event_more: false,
      access: nil,
      schedule_capabilities: [],
      page_title: "Loom · Runs"
    )
  end

  defp workspace_param(params) do
    case Map.fetch(params, "workspace") do
      :error -> nil
      {:ok, value} when is_binary(value) and byte_size(value) in 1..64 -> value
      _ -> "invalid!"
    end
  end

  defp selection_param(value) when value in [nil, ""], do: ""
  defp selection_param(value) when is_binary(value) and byte_size(value) <= 256, do: value
  defp selection_param(_), do: "invalid!"

  defp valid_status(s) when s in @statuses, do: s
  defp valid_status(_), do: ""
  defp activity_level(level) when level in ~w(debug info warning error), do: level
  defp activity_level(_), do: ""
  defp text(value, size) when is_binary(value), do: String.slice(value, 0, size)
  defp text(_, _), do: ""

  # A truncated bookmark could identify a different, valid decision.
  defp decision_param(value) when value in [nil, ""], do: ""
  defp decision_param(value) when is_binary(value) and byte_size(value) <= 64, do: value
  defp decision_param(_), do: "invalid"

  defp cursor(value) do
    case Integer.parse(text(value, 16)) do
      {n, ""} when n >= 0 and n <= 9_007_199_254_740_991 -> n
      _ -> 0
    end
  end

  def path(base, params) do
    query =
      params
      |> Enum.reject(fn {k, v} -> is_nil(v) or (k != "workspace" and v in ["", 0, "0"]) end)
      |> Map.new()
      |> URI.encode_query()

    if query == "", do: base, else: base <> "?" <> query
  end

  def run_path(base, id, params \\ %{}),
    do:
      path(
        String.trim_trailing(base, "/") <> "/runs/" <> URI.encode(id, &URI.char_unreserved?/1),
        params
      )

  @impl true
  def render(assigns) do
    ~H"""
    <div
      class="loom-dashboard"
      id="loom-dashboard"
      phx-hook="LoomShell"
      data-theme="dark"
      data-codec-endpoint={assigns[:codec] && @codec.endpoint}
      data-codec-credentials={assigns[:codec] && @codec.credentials}
    >
      <a href="#loom-content" class="loom-skip">Skip to content</a>
      <button class="loom-nav-overlay" data-sidebar-close aria-label="Close navigation" tabindex="-1"></button>
      <aside class="loom-sidebar" id="loom-sidebar" aria-label="Workspace navigation">
        <div
          class="loom-sidebar-resize"
          data-sidebar-resize
          role="separator"
          tabindex="0"
          aria-label="Resize navigation"
          aria-controls="loom-sidebar"
          aria-orientation="vertical"
          aria-valuemin="226"
          aria-valuemax="420"
          aria-valuenow="226"
          title="Drag to resize. Use arrow keys to adjust; double-click to reset."
        >
        </div>
        <div class="loom-sidebar-header">
          <.link
            navigate={Overview.path(@base_path, @params)}
            class="loom-brand"
            aria-label="Loom home"
            title="Loom home"
          ><.mark />
          <span class="loom-brand-wordmark">loom<span class="loom-brand-dot">.</span></span></.link>
          <button
            class="loom-sidebar-toggle"
            data-sidebar-toggle
            aria-controls="loom-sidebar"
            aria-expanded="true"
            aria-label="Collapse navigation"
            title="Collapse navigation"
          ><.icon name="sidebar" /></button>
        </div>
        <div :if={!@navigation} class="loom-workspace">
          <span class="loom-avatar">L</span><div>
            <strong>{if @access, do: @access.title, else: "Workspace"}</strong><small>Agent orchestration</small>
          </div>
        </div>
        <form
          :if={@navigation}
          id="workspace-navigation"
          phx-change="switch_workspace"
          phx-auto-recover="ignore"
          class="loom-workspace-switch"
        >
          <label for="workspace-select"><span class="loom-avatar">L</span><span>Workspace<small>Agent orchestration</small></span></label>
          <select id="workspace-select" name="workspace" aria-label="Workspace">
            <option
              :if={!Enum.any?(@navigation.targets, &(&1.id == @navigation.selected))}
              value=""
              selected
              disabled
            >
              Workspace unavailable
            </option>
            <option
              :for={target <- @navigation.targets}
              value={target.id}
              selected={target.id == @navigation.selected}
            >
              {target.label}
            </option>
          </select>
        </form>
        <div class="loom-sidebar-scroll">
          <nav aria-label="Dashboard navigation">
            <.link
              id="overview-nav"
              navigate={Overview.path(@base_path, @params)}
              class={["loom-nav-item", @live_action == :overview && "is-active"]}
              aria-label="Overview"
              title="Overview"
              aria-current={if @live_action == :overview, do: "page"}
            ><.icon name="overview" /><span class="loom-nav-text">Overview</span></.link>
            <p class="loom-nav-label">Activity</p>
            <.link
              navigate={path(@base_path, RunNavigation.to_list(@params))}
              class={[
                "loom-nav-item",
                @live_action in [:index, :show] && @params["view"] != "usage" && "is-active"
              ]}
              aria-label="Runs"
              title="Runs"
              aria-current={
                if @live_action in [:index, :show] && @params["view"] != "usage", do: "page"
              }
            ><.icon name="runs" /><span class="loom-nav-text">Runs</span></.link>
            <.link
              id="attention-nav"
              navigate={Attention.path(@base_path, Map.take(@params, ["workspace"]))}
              class={["loom-nav-item", @live_action == :attention && "is-active"]}
              aria-label="Needs attention"
              title="Needs attention"
              aria-current={if @live_action == :attention, do: "page"}
            ><.icon name="attention" /><span class="loom-nav-text">Needs attention</span></.link>
            <.link
              id="sessions-nav"
              navigate={Sessions.path(@base_path, Map.take(@params, ["workspace"]))}
              class={["loom-nav-item", @live_action == :sessions && "is-active"]}
              aria-label="Sessions"
              title="Sessions"
              aria-current={if @live_action == :sessions, do: "page"}
            ><.icon name="sessions" /><span class="loom-nav-text">Sessions</span></.link>
            <.link
              id="events-nav"
              navigate={Discovery.path(@base_path, :events, Map.take(@params, ["workspace"]))}
              class={["loom-nav-item", @live_action == :events && "is-active"]}
              aria-label="Events"
              title="Events"
              aria-current={if @live_action == :events, do: "page"}
            ><.icon name="events" /><span class="loom-nav-text">Events</span></.link>
            <p class="loom-nav-label">Triggers</p>
            <.link
              id="scheduled-nav"
              navigate={Discovery.path(@base_path, :scheduled, Map.take(@params, ["workspace"]))}
              class={["loom-nav-item", @live_action == :scheduled && "is-active"]}
              aria-label="Scheduled runs"
              title="Scheduled runs"
              aria-current={if @live_action == :scheduled, do: "page"}
            ><.icon name="scheduled" /><span class="loom-nav-text">Scheduled runs</span></.link>
            <.link
              :if={:read in @schedule_capabilities}
              id="schedules-nav"
              navigate={Schedules.path(@base_path, Map.take(@params, ["workspace"]))}
              class={["loom-nav-item", @live_action == :schedules && "is-active"]}
              aria-label="Cron jobs"
              title="Cron jobs"
              aria-current={if @live_action == :schedules, do: "page"}
            ><.icon name="schedules" /><span class="loom-nav-text">Cron jobs</span></.link>
            <.link
              id="webhooks-nav"
              navigate={Administration.path(@base_path, :webhooks, @params)}
              class={["loom-nav-item", @live_action == :webhooks && "is-active"]}
              aria-label="Webhooks"
              title="Webhooks"
              aria-current={if @live_action == :webhooks, do: "page"}
            ><.icon name="webhooks" /><span class="loom-nav-text">Webhooks</span></.link>
            <p class="loom-nav-label">Resources</p>
            <.link
              id="workflows-nav"
              navigate={Resources.workflow_path(@base_path, Map.take(@params, ["workspace"]))}
              class={["loom-nav-item", @live_action == :workflows && "is-active"]}
              aria-label="Workflows"
              title="Workflows"
              aria-current={if @live_action == :workflows, do: "page"}
            ><.icon name="workflows" /><span class="loom-nav-text">Workflows</span></.link>
            <.link
              :for={
                {tab, label, icon} <- [
                  {"workers", "Workers", "execution"},
                  {"sandboxes", "Sandboxes", "sandbox"},
                  {"capacity", "Capacity and limits", "limits"}
                ]
              }
              id={if tab == "workers", do: "execution-nav", else: tab <> "-nav"}
              navigate={
                if @live_action != :execution,
                  do:
                    Resources.execution_path(
                      @base_path,
                      Map.put(Map.take(@params, ["workspace"]), "resource_tab", tab)
                    )
              }
              patch={
                if @live_action == :execution,
                  do: Resources.execution_path(@base_path, Map.put(@params, "resource_tab", tab))
              }
              class={[
                "loom-nav-item",
                @live_action == :execution && @params["resource_tab"] == tab && "is-active"
              ]}
              aria-label={label}
              title={label}
              aria-current={
                if @live_action == :execution && @params["resource_tab"] == tab, do: "page"
              }
            ><.icon name={icon} /><span class="loom-nav-text">{label}</span></.link>
            <.link
              id="usage-nav"
              navigate={path(@base_path, Map.put(Map.take(@params, ["workspace"]), "view", "usage"))}
              class={[
                "loom-nav-item",
                @live_action == :index && @params["view"] == "usage" && "is-active"
              ]}
              aria-label="Usage"
              title="Usage"
              aria-current={if @live_action == :index && @params["view"] == "usage", do: "page"}
            ><.icon name="usage" /><span class="loom-nav-text">Usage</span></.link>
            <p class="loom-nav-label">Manage</p>
            <.link
              id="storage-nav"
              class={["loom-nav-item", @live_action == :storage && "is-active"]}
              navigate={
                path(
                  String.trim_trailing(@base_path, "/") <> "/storage",
                  Map.take(@params, ["workspace"])
                )
              }
              aria-label="Storage"
              title="Storage"
              aria-current={if @live_action == :storage, do: "page"}
            ><.icon name="storage" /><span class="loom-nav-text">Storage</span></.link>
            <.link
              :for={section <- [:settings, :organization]}
              id={"#{section}-nav"}
              navigate={Administration.path(@base_path, section, @params)}
              class={["loom-nav-item", @live_action == section && "is-active"]}
              aria-label={Administration.title(section)}
              title={Administration.title(section)}
              aria-current={if @live_action == section, do: "page"}
            ><.icon name={to_string(section)} /><span class="loom-nav-text">{Administration.title(
              section
            )}</span></.link>
            <p class="loom-nav-label">Learn</p>
            <a
              id="user-guide-nav"
              href={Loom.Dashboard.Guide.path(@base_path, @params)}
              target="_blank"
              rel="noopener"
              class="loom-nav-item"
              aria-label="User guide (opens in a new tab)"
              title="User guide (opens in a new tab)"
            ><.icon name="guide" /><span class="loom-nav-text">User guide</span></a>
          </nav>
        </div>
        <div class="loom-sidebar-bottom">
          <span class="loom-live-dot"></span>
          <span class="loom-sidebar-caption">Workflow operations<small>Powered by Loom</small></span>
        </div>
      </aside>
      <main class="loom-main">
        <header class="loom-topbar">
          <button
            class="loom-mobile-menu"
            data-sidebar-open
            aria-controls="loom-sidebar"
            aria-expanded="false"
            aria-label="Open navigation"
          ><.icon name="menu" /></button>
          <div class="loom-breadcrumb">
            {if @access, do: @access.title, else: "Workspace"} <span>/</span>
            <.link navigate={
              case @live_action do
                :storage ->
                  path(
                    String.trim_trailing(@base_path, "/") <> "/storage",
                    Map.take(@params, ["workspace"])
                  )

                action when action in [:settings, :organization, :webhooks] ->
                  Administration.path(@base_path, action, @params)

                action when action in [:events, :scheduled] ->
                  Discovery.path(@base_path, action, @params)

                :overview ->
                  Overview.path(@base_path, @params)

                :workflows ->
                  Resources.workflow_path(@base_path, Map.take(@params, ["workspace"]))

                :execution ->
                  Resources.execution_path(@base_path, Map.take(@params, ["workspace"]))

                :sessions ->
                  Sessions.path(@base_path, Map.take(@params, ["workspace"]))

                :schedules ->
                  Schedules.path(@base_path, Map.take(@params, ["workspace"]))

                :attention ->
                  Attention.path(@base_path, Map.take(@params, ["workspace"]))

                _ ->
                  path(@base_path, RunNavigation.to_list(@params))
              end
            }>{case @live_action do
              :storage ->
                "Storage"

              action when action in [:settings, :organization, :webhooks] ->
                Administration.title(action)

              :events ->
                "Events"

              :scheduled ->
                "Scheduled runs"

              :overview ->
                "Overview"

              :workflows ->
                "Workflows"

              :execution ->
                Resources.title(@params["resource_tab"])

              :sessions ->
                "Sessions"

              :schedules ->
                "Cron jobs"

              :attention ->
                "Needs attention"

              _ ->
                if(@params["view"] == "usage", do: "Usage", else: "Runs")
            end}</.link><span :if={@live_action == :show}>/ Run detail</span>
          </div>
          <button
            type="button"
            class="loom-command-trigger"
            data-command-open
            aria-label="Search pages"
            aria-keyshortcuts="Control+k Meta+k"
          ><.icon name="search" /><span>Search pages…</span><kbd>⌘ K</kbd></button>
          <a
            id="page-guide-link"
            class="loom-guide-help"
            href={
              Loom.Dashboard.Guide.path(
                @base_path,
                @params,
                Loom.Dashboard.Guide.chapter(@live_action, @params)
              )
            }
            target="_blank"
            rel="noopener"
            aria-label="Help for this page (opens in a new tab)"
            title="Help for this page (opens in a new tab)"
          ><.icon name="guide" /><span>Help for this page</span></a>
          <span class="loom-connection"><span class="loom-live-dot"></span><span class="loom-online-label">Live updates</span><span class="loom-offline-label">Reconnecting…</span></span>
          <.host_component :if={@account && @access} renderer={@account} access={@access} />
          <button
            type="button"
            class="loom-theme-toggle"
            data-theme-toggle
            aria-label="Switch to light theme"
            title="Switch to light theme"
          >
            <svg
              class="loom-theme-moon"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              stroke-width="1.7"
              aria-hidden="true"
            ><path d="M20.9 13a9 9 0 0 1-9.9-9.9A9 9 0 1 0 20.9 13Z" /></svg>
            <svg
              class="loom-theme-sun"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              stroke-width="1.7"
              aria-hidden="true"
            ><circle cx="12" cy="12" r="4" /><path d="M12 2v2m0 16v2M2 12h2m16 0h2M5 5l1.5 1.5m11 11L19 19M5 19l1.5-1.5m11-11L19 5" /></svg>
          </button>
        </header>
        <dialog
          id="loom-command"
          class="loom-command"
          phx-update="ignore"
          aria-labelledby="loom-command-title"
        >
          <header>
            <h2 id="loom-command-title">Find your next stop</h2><button
              type="button"
              data-command-close
              aria-label="Close search"
            >Esc</button>
          </header>
          <label class="loom-sr-only" for="loom-command-query">Search pages</label>
          <input
            id="loom-command-query"
            type="search"
            placeholder="Try runs, workers, or settings…"
            autocomplete="off"
          />
          <nav data-command-results aria-label="Search results"></nav>
          <p data-command-empty hidden>No matching pages.</p>
        </dialog>
        <section class="loom-content" id="loom-content" tabindex="-1">
          <div :if={@error} role="alert" class="loom-error">
            <.icon name="attention" /><h1>
              {case @live_action do
                action when action in [:workflows, :execution] -> "Resource data unavailable"
                :sessions -> "Session data unavailable"
                :schedules -> "Schedule data unavailable"
                :attention -> "Attention inbox unavailable"
                :storage -> "Storage unavailable"
                _ -> "Run data unavailable"
              end}
            </h1><p>
              {if @live_action == :attention && @error == :query_limit_exceeded,
                do:
                  "The inbox exceeds the configured discovery limit. Issues and counts are unavailable; your host can review the query limits.",
                else: error_text(@error)}
            </p><.link
              :if={@live_action == :attention}
              navigate={Attention.path(@base_path, Map.take(@params, ["workspace"]))}
              class="loom-button"
            >Return to inbox</.link><.link
              navigate={
                path(@base_path, Map.drop(RunNavigation.to_list(@params), ["cursor", "after"]))
              }
              class="loom-button"
            >Return to runs</.link>
          </div>
          <Discovery.page
            :if={is_nil(@error) && @live_action in [:events, :scheduled] && @discovery}
            state={@discovery}
            action={@live_action}
            params={@params}
            base={@base_path}
          />
          <Administration.page
            :if={
              is_nil(@error) && @live_action in [:settings, :organization, :webhooks] &&
                @administration
            }
            state={@administration}
            section={@live_action}
            access={@access}
            base={@base_path}
            params={@params}
            pending={@admin_pending}
            notice={@admin_notice}
          />
          <Overview.page
            :if={is_nil(@error) && @live_action == :overview}
            runs={@runs}
            aggregate={@aggregate}
            cohort_error={@cohort_error}
            history={@history}
            history_error={@history_error}
            attention={@attention}
            attention_error={@overview_attention_error}
            health={@overview_health}
            params={@params}
            base={@base_path}
          />
          <div :if={is_nil(@error) && @live_action == :storage} class="loom-heading">
            <div>
              <h1>Storage</h1>
              <p>Understand retained data, inspect archives and manage service recovery.</p>
            </div>
          </div>
          <Loom.Dashboard.Lifecycle.page
            :if={is_nil(@error) && @live_action == :storage && @lifecycle}
            data={@lifecycle}
          />
          <Loom.Dashboard.Operations.page
            :if={is_nil(@error) && @live_action == :storage && @operations}
            data={@operations}
            pending={@operations_pending}
            notice={@operations_notice}
          />
          <Resources.page
            :if={is_nil(@error) && @live_action in [:workflows, :execution] && @resources}
            action={@live_action}
            resources={@resources}
            inventory={@executor_inventory}
            telemetry={@telemetry}
            aggregate={@aggregate}
            cohort_error={@cohort_error}
            capacity={@capacity}
            outstanding={@outstanding}
            params={@params}
            base={@base_path}
            access={@access}
            workflow_actions={@workflow_actions}
          />
          <Sessions.page
            :if={is_nil(@error) && @live_action == :sessions && @sessions}
            page={@sessions}
            params={@params}
            base={@base_path}
          />
          <Attention.page
            :if={is_nil(@error) && @live_action == :attention && @attention}
            page={@attention}
            params={@params}
            base={@base_path}
          />
          <Loom.Dashboard.ScheduleComponents.page
            :if={is_nil(@error) && @live_action == :schedules}
            state={@schedules}
            params={@params}
            base={@base_path}
          />
          <.runs
            :if={is_nil(@error) && @live_action == :index}
            bulk={@bulk}
            search_bulk={@search_bulk}
            capacity={@capacity}
            outstanding={@outstanding}
            budget={@budget}
            bulk_enabled={@bulk_enabled}
            bulk_selectable={@bulk_selectable}
            runs={@runs}
            columns={@columns}
            available_columns={@available_columns}
            preference_scope={@preference_scope}
            pending_results={@pending_results}
            aggregate={@aggregate}
            cohort_error={@cohort_error}
            history={@history}
            history_error={@history_error}
            executor_inventory={@executor_inventory}
            telemetry={@telemetry}
            params={@params}
            base={@base_path}
            next_cursor={@next_cursor}
            has_more={@has_more}
          >
            <:actions>
              <.host_component :if={@runs_actions} renderer={@runs_actions} access={@access} />
            </:actions>
          </.runs>
          <p
            :if={@action_notice && !@error}
            id="action-notice"
            role="status"
            class="loom-action-notice"
          >
            {@action_notice}
          </p>
          <.detail
            :if={is_nil(@error) && @run}
            run={@run}
            actions={@actions}
            pending={@pending_action}
            failure_event={@failure_event}
            selected={@selected}
            graph={@graph}
            events={@events}
            base={@base_path}
            params={@params}
            event_more={@event_more}
            event_cursor={@event_cursor}
            event_history={@event_history}
            event_cursor_reset={@event_cursor_reset}
            evidence={@evidence}
            evidence_error={@evidence_error}
            activity={@activity}
            inspection={@inspection}
            approvals={@approvals}
            measurements={@measurements}
            timeline={@timeline}
            spans={@spans}
            journal={@journal}
            artifacts={@artifacts}
          />
        </section>
        <footer class="loom-footer">
          LOOM ENGINE
          <span>Workflows, with context.</span><span>Control API · Events &amp; Query API</span>
        </footer>
      </main>
    </div>
    """
  end

  @doc false
  def host_component(%{renderer: {module, function}} = assigns),
    do: apply(module, function, [assigns])
end
