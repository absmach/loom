# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Components do
  use Phoenix.Component
  alias Loom.Dashboard.{Live, RunNavigation, RunPreferences}
  alias Phoenix.LiveView.JS

  def mark(assigns) do
    ~H"""
    <svg width="29" height="32" viewBox="0 0 29 32" fill="none" aria-hidden="true"><path
      d="M3 6L14.5 0L26 6V20L14.5 27L3 20V6Z"
      stroke="currentColor"
      stroke-width="2"
    /><path
      d="M3 6L14.5 13L26 6M14.5 13V27M3 13L14.5 20L26 13"
      stroke="currentColor"
      stroke-width="2"
    /></svg>
    """
  end

  attr(:name, :string, required: true)

  def icon(assigns) do
    ~H"""
    <svg
      width="18"
      height="18"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      stroke-width="1.6"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path :if={@name == "overview"} d="M3 3h7v7H3zM14 3h7v7h-7zM3 14h7v7H3zM14 14h7v7h-7z" />
      <path
        :if={@name == "settings"}
        d="M9 3h6v3l2 1 2-1 2 3-2 2v2l2 2-2 3-2-1-2 1v3H9v-3l-2-1-2 1-2-3 2-2v-2L3 9l2-3 2 1 2-1V3ZM15 12a3 3 0 1 1-6 0 3 3 0 0 1 6 0"
      />
      <path
        :if={@name == "organization"}
        d="M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2M22 21v-2a4 4 0 0 0-3-3.87M16 3a4 4 0 0 1 0 8M13 7a4 4 0 1 1-8 0 4 4 0 0 1 8 0"
      />
      <path
        :if={@name == "webhooks"}
        d="M8 12a4 4 0 1 1-4 4h8M16 12a4 4 0 1 0 4 4M12 8a4 4 0 1 0-4-4l8 12"
      />
      <path :if={@name == "sandbox"} d="m12 3 9 5v9l-9 5-9-5V8l9-5zM3 8l9 5 9-5M12 13v9" />
      <path
        :if={@name == "limits"}
        d="M4 19a10 10 0 1 1 16 0H4ZM12 4v2M5 8l1.5 1M19 8l-1.5 1M3 14h2M19 14h2M12 14l4-4M13 14a1 1 0 1 1-2 0 1 1 0 0 1 2 0"
      />
      <path :if={@name == "usage"} d="M3 21h18M6 17V9M12 17V3M18 17v-5" />
      <path
        :if={@name == "events"}
        d="M5 7v3m0 4v3M7 5h13M7 12h9M7 19h11M7 5a2 2 0 1 1-4 0 2 2 0 0 1 4 0M7 12a2 2 0 1 1-4 0 2 2 0 0 1 4 0M7 19a2 2 0 1 1-4 0 2 2 0 0 1 4 0"
      />
      <path :if={@name == "sidebar"} d="M3 4h18v16H3zM9 4v16m7-12-4 4 4 4" />
      <path :if={@name == "menu"} d="M4 6h16M4 12h16M4 18h16" />
      <path :if={@name == "sessions"} d="M4 4h12v11H8l-4 3V4zM9 19h7l4 3V9" />
      <path :if={@name == "workflows"} d="M9 3h6v6H9zM3 15h6v6H3zM15 15h6v6h-6zM12 9v3M6 15v-3h12v3" />
      <path :if={@name == "execution"} d="M3 4h18v6H3zM3 14h18v6H3zM7 7h.01M7 17h.01M11 7h6M11 17h6" />
      <path
        :if={@name == "storage"}
        d="M20 6c0 2-3.6 3-8 3S4 8 4 6s3.6-3 8-3 8 1 8 3ZM4 6v12c0 2 3.6 3 8 3s8-1 8-3V6M4 12c0 2 3.6 3 8 3s8-1 8-3"
      />
      <path :if={@name == "schedules"} d="M5 5h14v16H5zM8 3v4M16 3v4M5 10h14M9 14h2M13 17h2" />
      <path :if={@name == "scheduled"} d="M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0M12 7v5l3 2" />
      <path :if={@name == "runs"} d="M4 5h16v14H4zM8 9h8M8 13h5" />
      <path :if={@name == "attention"} d="M12 3L2 21h20L12 3zM12 9v5m0 3v.2" />
      <path :if={@name == "search"} d="M21 21l-5-5M18 10a8 8 0 1 1-16 0a8 8 0 0 1 16 0" />
      <path
        :if={@name == "guide"}
        d="M12 5v16M12 5C9 2 4 3 2 4v15c4-2 7-1 10 2 3-3 6-4 10-2V4c-2-1-7-2-10 1Z"
      />
      <path :if={@name == "operation"} d="M13 2L4 14h7l-1 8 10-13h-7l0-7z" />
      <path :if={@name == "gate"} d="M12 2l8 4v6c0 5-8 10-8 10S4 17 4 12V6l8-4zM8 12l3 3 5-6" />
    </svg>
    """
  end

  attr(:status, :atom, required: true)

  def badge(assigns) do
    ~H"""
    <span class={"loom-badge status-#{@status}"}><span></span>{label(@status)}</span>
    """
  end

  attr(:outstanding, :map, default: nil)
  attr(:budget, :map, default: nil)
  attr(:capacity, :map, default: nil)
  attr(:bulk, :map, default: nil)
  attr(:search_bulk, :map, default: nil)
  attr(:bulk_enabled, :boolean, default: false)
  attr(:bulk_selectable, :list, default: [])
  attr(:cohort_error, :atom, default: nil)
  attr(:history, :map, default: nil)
  attr(:history_error, :atom, default: nil)
  attr(:executor_inventory, :map, default: nil)
  attr(:telemetry, :map, default: nil)
  attr(:aggregate, :map, required: true)
  attr(:runs, :list, required: true)
  attr(:params, :map, required: true)
  attr(:base, :string, required: true)
  attr(:next_cursor, :string, required: true)
  attr(:has_more, :boolean, required: true)

  attr(:columns, :any, default: nil)
  attr(:available_columns, :any, default: nil)
  attr(:preference_scope, :any, default: nil)
  attr(:pending_results, :integer, default: 0)
  slot(:actions)

  def runs(assigns) do
    available = assigns.available_columns || RunPreferences.catalog()
    columns = assigns.columns || RunPreferences.columns(assigns.params["columns"], available)
    portable = RunPreferences.portable(assigns.params, available)

    assigns =
      assign(assigns,
        view: Loom.Dashboard.RunsView.resolve(assigns.params),
        available_columns: available,
        columns: columns,
        portable: portable
      )

    ~H"""
    <div
      id="runs-collection"
      phx-hook="LoomRuns"
      data-scope={@preference_scope}
      data-base={@base}
      data-view={@view}
      data-view-config={Jason.encode!(@portable)}
      data-view-url={Live.path(@base, Map.merge(@portable, Map.take(@params, ["workspace"])))}
    >
      <div class="loom-heading loom-runs-heading">
        <div>
          <p :if={@view != "usage"} class="loom-eyebrow">Workspace overview</p>
          <h1>
            {if @view == "usage", do: "Usage", else: "Runs"}<span
              :if={@aggregate && @view != "usage"}
              class="loom-count"
            >{@aggregate.total}</span>
          </h1>
          <p>
            {if @view == "usage",
              do: "Consumption, verified charges and what is still unknown.",
              else: "Follow your workflows, inspect results, and keep work moving."}
          </p>
        </div>
        <div class="loom-runs-tools">
          {if @view != "usage", do: render_slot(@actions)}
          <.link
            :if={@view == "usage"}
            id="usage-runs-back"
            class="loom-button"
            patch={Live.path(@base, Map.put(@params, "view", "all"))}
          >Inspect runs →</.link>
          <button id="refresh-runs" class="loom-button" phx-click="refresh_runs">
            <span :if={@pending_results > 0} id="runs-new-results" role="status">Results changed · Refresh</span>
            <span :if={@pending_results == 0}>Refresh results</span>
          </button>
          <details
            id="run-view-options"
            class="loom-view-options"
            phx-mounted={JS.ignore_attributes("open")}
          >
            <summary class="loom-button">Columns &amp; saved views</summary>
            <div class="loom-view-options-body">
              <form id="run-columns" phx-change="run_columns">
                <fieldset>
                  <legend>Visible columns</legend>
                  <p class="loom-muted">Workflow/run and status are always shown.</p>
                  <input type="hidden" name="columns[_none]" value="1" />
                  <label :for={{id, name, _} <- @available_columns}>
                    <input
                      type="checkbox"
                      name={"columns[#{id}]"}
                      value="1"
                      checked={Enum.any?(@columns, &(elem(&1, 0) == id))}
                    /> {name}
                  </label>
                </fieldset>
              </form>
              <div id="run-saved-views" phx-update="ignore">
                <label>View name<input
                  id="run-view-name"
                  maxlength="64"
                  placeholder="e.g. Failed runs"
                /></label>
                <button type="button" id="save-run-view" class="loom-button">Save current view</button>
                <label>Saved views<select id="saved-run-view"><option value="">
                  Choose a saved view
                </option></select></label>
                <div class="loom-runs-tools">
                  <button type="button" id="apply-run-view" class="loom-button">Apply view</button>
                  <button type="button" id="delete-run-view" class="loom-button">Delete view</button>
                  <button type="button" id="copy-run-view" class="loom-button">Copy view link</button>
                </div>
                <input id="run-view-link" aria-label="Portable view link" readonly hidden />
                <p id="run-view-notice" role="status" class="loom-muted"></p>
                <p class="loom-muted">
                  Saved in this browser for this workspace and account. Views contain filters and columns only, with a fixed UTC range.
                </p>
              </div>
            </div>
          </details>
        </div>
      </div>
      <nav :if={@view != "usage"} id="runs-views" class="loom-view-tabs" aria-label="Runs views">
        <.link
          :for={{view, name} <- Loom.Dashboard.RunsView.tabs()}
          id={"runs-view-#{view}"}
          patch={Live.path(@base, @params |> Map.delete("id") |> Map.put("view", view))}
          aria-current={if @view == view, do: "page"}
          class={[@view == view && "is-active"]}
        >{name}</.link>
      </nav>
      <div :if={@aggregate}>
        <div
          :if={@view != "usage"}
          class={["loom-run-summary", @view == "metrics" && "loom-stats"]}
          id="run-aggregate"
        >
          <div class="loom-stat" id="aggregate-total">
            <span>Matching runs</span><strong>{@aggregate.total}</strong><small>All pages · selected creation range</small>
          </div>
          <div
            :for={
              status <-
                if(@view == "metrics",
                  do: [:running, :waiting_for_approval],
                  else: [:running, :waiting_for_approval, :failed]
                )
            }
            class="loom-stat"
            id={"aggregate-#{status}"}
          >
            <span><i class={"loom-dot status-#{status}"}></i>{label(status)}</span><strong>{Map.fetch!(
              @aggregate.by_status,
              status
            )}</strong><small>Current outcome in this cohort</small>
          </div>
          <div :if={@view == "metrics"} class="loom-stat" id="aggregate-duration">
            <span>Mean terminal duration</span><strong>{duration(@aggregate.terminal_duration.mean_ms)}</strong><small>{@aggregate.terminal_duration.known_count} known · {@aggregate.terminal_duration.unknown_count} unknown</small>
          </div>
        </div>
        <div :if={@view == "metrics"} class="loom-cohort-outcomes" aria-label="Other run outcomes">
          <span
            :for={status <- [:completed, :failed, :rejected, :cancelled, :cancelling, :suspended]}
            id={"aggregate-#{status}"}
          >
            {label(status)} <strong>{Map.fetch!(@aggregate.by_status, status)}</strong>
          </span>
        </div>
        <p class="loom-muted" id="aggregate-freshness">
          Runs created from {String.replace(@params["from"], "T", " ")} UTC
          up to {String.replace(@params["to"], "T", " ")} UTC (exclusive).
          Outcomes as of <time datetime={iso(@aggregate.as_of_unix_ms)}>{timestamp(@aggregate.as_of_unix_ms)}</time>.
          <span :if={@view == "metrics"}>Duration covers completed, failed, rejected and cancelled runs; — means no known durations.</span>
        </p>
      </div>
      <details
        id={"collection-filters-#{@view}"}
        class="loom-collection-filters"
        open={@view != "usage"}
        phx-mounted={JS.ignore_attributes("open")}
      >
        <summary hidden={@view != "usage"} class="loom-button">
          Filter usage · creation range and run status
        </summary>
        <div class="loom-panel loom-run-controls">
          <form phx-change="filter" phx-submit="filter" id="run-filters" class="loom-filters">
            <label class="loom-search"><.icon name="search" /><span class="loom-sr-only">Search runs</span><input
              name="filters[q]"
              value={@params["q"]}
              placeholder="Search workflows or run IDs…"
              phx-debounce="250"
              maxlength="64"
            /></label>
            <label class="loom-select"><span>Status</span><select
              name="filters[status]"
              aria-label="Filter by status"
            ><option value="">All statuses</option><option
              :for={status <- statuses()}
              value={to_string(status)}
              selected={@params["status"] == to_string(status)}
            >
              {label(status)}
            </option></select></label>
            <.link
              :if={@params["q"] != "" || @params["status"] != ""}
              patch={
                Live.path(
                  @base,
                  Map.drop(@params, ["id", "q", "status", "after", "cursor"])
                )
              }
              class="loom-text-link"
            >Clear filters</.link>
          </form>
          <form phx-submit="filter_range" id="run-range" class="loom-filters">
            <label class="loom-select"><span>Range from (UTC)</span><input
              type="datetime-local"
              step="1"
              name="range[from]"
              aria-label="Range from (UTC)"
              value={@params["from"]}
              required
            /></label>
            <label class="loom-select"><span>Range before (UTC)</span><input
              type="datetime-local"
              step="1"
              name="range[to]"
              aria-label="Range before (UTC)"
              value={@params["to"]}
              required
            /></label>
            <button type="submit" class="loom-button">Apply range</button>
            <.link
              patch={
                Live.path(
                  @base,
                  Map.take(@params, [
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
                )
              }
              class="loom-text-link"
            >Latest 24 hours</.link>
          </form>
        </div>
      </details>
      <p :if={@params["status"] == "waiting_for_approval"} class="loom-muted loom-view-description">
        Approval status filter · runs within the selected creation range.
      </p>
      <p :if={@cohort_error} id="cohort-error" role="alert" class="loom-action-notice">
        {error_text(@cohort_error)}
      </p>
      <section :if={@view == "all"} id="runs-all" class="loom-panel">
        <.bulk_panel :if={@bulk} bulk={@bulk} enabled={@bulk_enabled} batch={@params["batch"]} />
        <Loom.Dashboard.SearchBulk.panel :if={@search_bulk} state={@search_bulk} />
        <div :if={!@cohort_error} class="loom-table-scroll">
          <table
            class="loom-table"
            id="runs-table"
            aria-label={
              if @params["after"] in [nil, ""],
                do: "Runs, newest created first",
                else: "Runs, legacy workflow-ID order"
            }
          >
            <thead>
              <tr>
                <th :if={@bulk_enabled}><span class="loom-sr-only">Select for batch action</span></th>
                <th>Workflow / run</th><th>Status</th><th
                  :for={{id, name, _} <- @columns}
                  data-column={id}
                >
                  {name}
                </th><th>
                  <span class="loom-sr-only">Inspect</span>
                </th>
              </tr>
            </thead><tbody>
              <tr
                :for={run <- @runs}
                id={"run-#{run.workflow_id}"}
                data-outside={to_string(Map.get(run, :outside_page, false))}
              >
                <td
                  :if={Map.get(run, :outside_page, false)}
                  colspan={3 + length(@columns) + if(@bulk_enabled, do: 1, else: 0)}
                  class="loom-run-placeholder"
                >
                  Outside the latest results. Refresh results to update this position.
                </td>
                <td :if={@bulk_enabled && !Map.get(run, :outside_page, false)}>
                  <button
                    :if={run.workflow_id in @bulk_selectable}
                    type="button"
                    id={"bulk-select-#{run.workflow_id}"}
                    class="loom-bulk-select"
                    aria-label={"Select #{run.name} for #{if @bulk.operation == :retry, do: "retry", else: "cancellation"}"}
                    aria-pressed={to_string(Map.has_key?(@bulk.selection, run.workflow_id))}
                    phx-click="bulk_toggle"
                    phx-value-id={run.workflow_id}
                    phx-value-revision={run.revision}
                    disabled={!is_nil(@bulk.command) or @params["batch"] not in [nil, ""]}
                  >{if Map.has_key?(@bulk.selection, run.workflow_id), do: "✓", else: "+"}</button>
                </td>
                <td :if={!Map.get(run, :outside_page, false)}>
                  <.link
                    navigate={Live.run_path(@base, run.workflow_id, RunNavigation.from_list(@params))}
                    class="loom-run-name"
                  ><span class="loom-run-icon"><.icon name="runs" /></span><span><strong>{run.name}</strong><small>{run.host_run_id}</small></span></.link>
                </td>
                <td :if={!Map.get(run, :outside_page, false)}>
                  <.badge status={run.status} /><small
                    :if={collection_reason(run.status)}
                    class="loom-run-reason"
                  >{collection_reason(run.status)}</small>
                </td>
                <td
                  :for={column <- @columns}
                  :if={!Map.get(run, :outside_page, false)}
                  data-column={elem(column, 0)}
                  class="loom-muted"
                >
                  {run_column(run, column)}
                </td>
                <td :if={!Map.get(run, :outside_page, false)}>
                  <.link
                    navigate={Live.run_path(@base, run.workflow_id, RunNavigation.from_list(@params))}
                    class="loom-row-arrow"
                    aria-label={"Inspect #{run.name}"}
                  >↗</.link>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        <div :if={@runs == [] && !@cohort_error} class="loom-empty">
          <.icon name="runs" /><h3>
            {if @params["q"] != "" or @params["status"] != "",
              do: "No matching runs",
              else: "No runs in this time range"}
          </h3><p>
            {if @params["q"] != "" or @params["status"] != "",
              do: "Clear the search or status filter, or choose a wider creation range.",
              else: "Choose a wider creation range, or submit a workflow from your product."}
          </p>
        </div>
        <div class="loom-pagination">
          <span :if={!@cohort_error}>{Enum.count(@runs, &(!Map.get(&1, :outside_page, false)))} runs shown<span :if={
            Enum.any?(@runs, &Map.get(&1, :outside_page, false))
          }> · positions held until refresh</span></span><div>
            <.link
              :if={@params["after"] != "" || @params["cursor"] not in [nil, ""]}
              patch={
                Live.path(
                  @base,
                  Map.take(@params, [
                    "workspace",
                    "view",
                    "columns",
                    "batch",
                    "capacity",
                    "outstanding",
                    "budget",
                    "q",
                    "status",
                    "from",
                    "to"
                  ])
                )
              }
              class="loom-button"
            >First page</.link><.link
              :if={@has_more}
              patch={
                Live.path(
                  @base,
                  Map.put(
                    Map.take(@params, [
                      "workspace",
                      "view",
                      "columns",
                      "batch",
                      "capacity",
                      "outstanding",
                      "budget",
                      "q",
                      "status",
                      "from",
                      "to"
                    ]),
                    if(@params["after"] == "", do: "cursor", else: "after"),
                    @next_cursor
                  )
                )
              }
              class="loom-button"
            >Next page →</.link>
          </div>
        </div>
      </section>
      <section :if={@view == "metrics"} id="runs-metrics" aria-label="Run metrics">
        <.finish_history :if={@history || @history_error} history={@history} error={@history_error} />
      </section>
      <section :if={@view == "usage"} id="runs-usage" aria-label="Run usage">
        <.usage
          :if={@aggregate && Map.has_key?(@aggregate, :usage)}
          usage={@aggregate.usage}
          base={@base}
          params={@params}
        />
        <details
          :if={@budget}
          id="usage-budget-details"
          class="loom-evidence-disclosure"
          open={@budget.draft != nil || @budget.command != nil || @params["budget"] not in [nil, ""]}
          phx-mounted={JS.ignore_attributes("open")}
        >
          <summary>Instance operation budget · inspect and change</summary>
          <p class="loom-muted loom-view-description">
            Budget controls apply to the entire instance; run filters do not narrow their scope.
          </p>
          <Loom.Dashboard.Budget.panel state={@budget} receipt_id={@params["budget"]} />
        </details>
      </section>
      <section :if={@view == "execution"} id="runs-execution">
        <.link navigate={
          Loom.Dashboard.Resources.execution_path(@base, Map.put(@params, "resource_tab", "capacity"))
        }>Open Execution →</.link>
      </section>
      <div class="loom-note">
        <span class="loom-note-symbol">i</span><p>
          Each run stays with its host. Closing this dashboard leaves your workflows running.
        </p>
      </div>
    </div>
    """
  end

  attr(:bulk, :map, required: true)
  attr(:enabled, :boolean, required: true)
  attr(:batch, :string, default: nil)

  def bulk_panel(assigns) do
    ~H"""
    <section
      :if={@bulk.operations != [] or @batch not in [nil, ""]}
      id={if @bulk.operation == :retry, do: "bulk-retry", else: "bulk-cancellation"}
      class={[
        "loom-bulk",
        map_size(@bulk.selection) == 0 && is_nil(@bulk.command) && @batch in [nil, ""] &&
          "loom-bulk-idle"
      ]}
      aria-label={if @bulk.operation == :retry, do: "Bulk retry", else: "Bulk cancellation"}
    >
      <div class="loom-panel-title">
        <h3>
          {if @bulk.operation == :retry, do: "Retry verified attempts", else: "Cancel selected runs"}
        </h3>
        <span :if={!@bulk.confirmed} id="bulk-selection-count">{map_size(@bulk.selection)} / 20 selected</span>
      </div>
      <div
        :if={!@bulk.confirmed and @batch in [nil, ""]}
        class="loom-bulk-buttons"
        aria-label="Batch operation"
      >
        <button
          :for={operation <- @bulk.operations}
          type="button"
          class="loom-button"
          id={"bulk-mode-#{operation}"}
          phx-click="bulk_operation"
          phx-value-operation={operation}
          aria-pressed={to_string(@bulk.operation == operation)}
        >
          {if operation == :retry, do: "Retry verified attempts", else: "Cancel runs"}
        </button>
      </div>
      <p :if={!@bulk.confirmed and @bulk.operation == :retry} class="loom-muted">
        Select suspended runs with a verified safe retry. Check the outcome on a run first if it is not selectable.
      </p>
      <p :if={!@bulk.confirmed and map_size(@bulk.selection) > 0} class="loom-muted">
        Select runs across pages. Filters keep your selection; changing operation, workspace or reloading clears an unconfirmed selection.
      </p>
      <p :if={@bulk.notice} id="bulk-notice" role="status" class="loom-action-notice">
        {@bulk.notice}
      </p>
      <div :if={map_size(@bulk.selection) > 0 and is_nil(@bulk.command)} class="loom-bulk-buttons">
        <button type="button" class="loom-button" id="bulk-preview" phx-click="bulk_preview">
          {if @bulk.operation == :retry, do: "Review retries", else: "Review cancellation"}
        </button>
        <button type="button" class="loom-button" phx-click="bulk_clear">Clear selection</button>
      </div>
      <div :if={is_map(@bulk.command) and !@bulk.confirmed} id="bulk-preview-panel">
        <h3>Review {length(@bulk.command.targets)} runs</h3>
        <p>
          Only these revisions{if @bulk.operation == :retry, do: " and original attempts"} will be submitted. Runs that change will be rejected individually.
        </p>
        <ul class="loom-bulk-targets">
          <li :for={target <- @bulk.command.targets} data-bulk-target={target.workflow_id}>
            <strong>{@bulk.selection[target.workflow_id].name}</strong>
            <span>{target.workflow_id} · revision {target.expected_revision}</span>
            <span :if={@bulk.operation == :retry}>Step {target.step_id} · original attempt {target.attempt_id} · verified safe retry</span>
          </li>
        </ul>
        <form id="bulk-confirm" phx-submit="bulk_confirm" phx-auto-recover="ignore">
          <label for="bulk-reason">{if @bulk.operation == :retry,
            do: "Retry reason",
            else: "Cancellation reason"}</label>
          <textarea id="bulk-reason" name="bulk[reason]" required maxlength="4096" rows="3"></textarea>
          <p class="loom-muted">
            {if @bulk.operation == :retry,
              do:
                "Retry requests a new attempt using the original inputs. Evidence, permission, deadline and capacity are checked again.",
              else: "Cancellation is a request. Active effects may still need reconciliation."}
          </p>
          <div class="loom-bulk-buttons">
            <button
              type="submit"
              id="bulk-confirm-submit"
              class="loom-button loom-danger"
              phx-disable-with="Requesting…"
            >Confirm batch {if @bulk.operation == :retry, do: "retry", else: "cancellation"}</button>
            <button type="button" class="loom-button" phx-click="bulk_clear">Discard selection</button>
          </div>
        </form>
      </div>
      <p :if={@bulk.busy} id="bulk-working" role="status">
        Requesting {if @bulk.operation == :retry, do: "retries", else: "cancellation"}… You can keep inspecting the dashboard.
      </p>
      <div :if={@bulk.confirmed} id="bulk-receipt">
        <p class="loom-muted loom-bulk-id">Batch {@bulk.command.command_id}</p>
        <p><strong>Reason:</strong> {@bulk.command.reason}</p>
        <p :if={@bulk.result} id="bulk-progress" role="status">
          {if @bulk.result.status == :complete, do: "Batch processed", else: "Batch has pending items"} · {@bulk.result.counts.accepted} accepted · {@bulk.result.counts.rejected} rejected · {@bulk.result.counts.pending} pending · {@bulk.result.counts.withheld} withheld
        </p>
        <p class="loom-muted">
          {if @bulk.operation == :retry,
            do:
              "Accepted means a new attempt was admitted; it does not guarantee dispatch or success.",
            else: "Accepted means cancellation was requested, not that every effect stopped."} Reloading reads saved outcomes without sending work.
        </p>
        <ul :if={@bulk.result} id="bulk-results" class="loom-bulk-targets">
          <li :for={row <- @bulk.result.results} data-bulk-result={row.workflow_id}>
            <span>{row.workflow_id} · revision {row.expected_revision}</span>
            <span :if={@bulk.operation == :retry}>Step {row.step_id} · original attempt {row.attempt_id}</span>
            <strong>{label(row.status)}</strong>
            <span :if={row[:code]}>{if row.status == :withheld,
              do: "Outcome not shared by current access.",
              else: Loom.Dashboard.Actions.error(row.code)}</span>
          </li>
        </ul>
        <button
          :if={@enabled and !@bulk.busy and (is_nil(@bulk.result) or @bulk.result.status == :pending)}
          type="button"
          id="bulk-continue"
          class="loom-button"
          phx-click="bulk_continue"
        >Continue this batch</button>
      </div>
      <button
        :if={@batch not in [nil, ""] and !@bulk.busy}
        type="button"
        id="bulk-close"
        class="loom-button"
        phx-click="bulk_clear"
      >Close batch</button>
    </section>
    """
  end

  attr(:telemetry, :map, required: true)

  def api_telemetry(assigns) do
    ~H"""
    <section class="loom-panel loom-telemetry" id="api-telemetry" aria-label="API telemetry">
      <div class="loom-panel-title">
        <h2>API telemetry</h2><span>Entire instance · since startup</span>
      </div>
      <p :if={@telemetry.status != :available} class="loom-muted" id="telemetry-status" role="status">
        {telemetry_status(@telemetry.status)}
      </p>
      <div :if={@telemetry.status == :available}>
        <p class="loom-muted" id="telemetry-freshness">
          Counters started <time datetime={iso(@telemetry.started_at_unix_ms)}>{timestamp(@telemetry.started_at_unix_ms)}</time>.
          Read at <time datetime={iso(@telemetry.as_of_unix_ms)}>{timestamp(@telemetry.as_of_unix_ms)}</time>.
          Calls from all scopes are included. Workflow filters and the selected time range do not apply.
        </p>
        <details id="api-telemetry-details" phx-mounted={JS.ignore_attributes("open")}>
          <summary>Inspect API calls and latency</summary>
          <div
            class="loom-table-scroll"
            tabindex="0"
            role="region"
            aria-label="API counters and latency"
          >
            <table class="loom-table" id="api-telemetry-table">
              <caption class="loom-sr-only">Validated API completions since instance startup</caption>
              <thead>
                <tr>
                  <th>API</th><th>Calls</th><th>OK replies</th><th>Error replies</th><th>
                    Exceptions
                  </th><th>Mean latency</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={row <- @telemetry.series} data-api={"#{row.category}.#{row.operation}"}>
                  <td>{label(row.category)} · {row.operation}</td><td>{row.count}</td><td>
                    {row.ok_count}
                  </td><td>{row.error_count}</td><td>{row.exception_count}</td><td>
                    {api_latency(row.mean_duration_us)}
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </details>
        <p class="loom-muted" id="telemetry-boundary">
          Counts include repeated calls and authorization refusals. An OK reply does not prove a workflow or external effect completed.
          Invalid inputs, interrupted callers and telemetry reads are excluded. Counters reset when the instance restarts; durable run history and accounting are separate.
        </p>
      </div>
    </section>
    """
  end

  defp api_latency(:null), do: "—"
  defp api_latency(us), do: "#{Float.round(us / 1000, 3)} ms"
  defp telemetry_status(:not_configured), do: "The host has not enabled API telemetry."
  defp telemetry_status(:forbidden), do: "Instance-wide telemetry is not shared by host policy."

  defp telemetry_status(:counter_limit_exceeded),
    do: "Telemetry counters exceeded the supported integer range. Measurements are unavailable."

  defp telemetry_status(_), do: "API telemetry is unavailable."

  attr(:usage, :map, required: true)
  attr(:base, :string, default: "/loom")
  attr(:params, :map, default: %{})

  def usage(assigns) do
    usage = assigns.usage
    total = Map.get(usage, :total_attempts, 0)

    rows =
      for {key, label, color} <- [
            {:verified_count, "Verified", "var(--loom-accent)"},
            {:reserved_count, "Reserved", "var(--loom-amber)"},
            {:unaccounted_count, "Without accounting", "var(--loom-muted)"},
            {:released_count, "Released", "var(--loom-green)"},
            {:denied_count, "Denied", "var(--loom-red)"}
          ],
          do: %{label: label, count: Map.get(usage, key, 0), color: color}

    {segments, _} =
      Enum.map_reduce(rows, 0, fn row, start ->
        stop = start + if(total > 0, do: row.count / total * 100, else: 0)
        {"#{row.color} #{start}% #{stop}%", stop}
      end)

    assigns =
      assign(assigns,
        accounting_rows: rows,
        accounting_gradient:
          if(total > 0,
            do: "conic-gradient(#{Enum.join(segments, ",")})",
            else: "var(--loom-border)"
          )
      )

    ~H"""
    <section class="loom-panel loom-usage" id="cohort-usage" aria-label="Cohort usage">
      <p :if={@usage.status != :available} class="loom-muted" role="status" id="usage-status">
        {usage_status(@usage.status)} Totals are unknown. Run totals remain available.
      </p>
      <div :if={@usage.status == :available}>
        <div class="loom-stats">
          <div class="loom-stat" id="usage-verified">
            <span>Verified usage · microunits</span><strong class={
              is_integer(@usage.verified_usage_microunits) && "loom-success"
            }>{metric(@usage.verified_usage_microunits)}</strong><small>{@usage.verified_count} verified attempts · includes corrections</small>
          </div>
          <div class="loom-stat" id="usage-reserved">
            <span>Unresolved reservations · microunits</span><strong class={
              @usage.reserved_count > 0 && "status-waiting_gate"
            }>{metric(@usage.reserved_microunits)}</strong><small>{@usage.reserved_count} attempts awaiting verified usage</small>
          </div>
          <div class="loom-stat" id="usage-total">
            <span>Total usage · microunits</span><strong>{metric(@usage.total_usage_microunits)}</strong><small>{if @usage.complete,
              do: "Complete accounting coverage",
              else: "Incomplete accounting coverage"}</small>
          </div>
          <div class="loom-stat" id="usage-attempts">
            <span>Stored attempts</span><strong>{@usage.total_attempts}</strong><small>{@usage.unaccounted_count} without accounting · all matching runs</small>
          </div>
        </div>
        <div class="loom-usage-overview-grid">
          <section class="loom-panel">
            <div class="loom-panel-title">
              <h2>Accounting coverage</h2><span>All pages · selected creation cohort</span>
            </div>
            <table class="loom-table">
              <thead>
                <tr>
                  <th>Evidence</th><th>Attempts</th>
                </tr>
              </thead><tbody>
                <tr :for={row <- @accounting_rows}>
                  <td>
                    <span class="loom-chart-key" style={"background: #{row.color}"}></span>{row.label}
                  </td><td>{row.count}</td>
                </tr>
              </tbody>
            </table>
          </section>
          <section class="loom-panel loom-coverage-chart">
            <div class="loom-panel-title">
              <h2>Attempt accounting</h2>
            </div>
            <div
              class="loom-donut"
              style={"background: #{@accounting_gradient}"}
              role="img"
              aria-label={Enum.map_join(@accounting_rows, ", ", &"#{&1.label}: #{&1.count} attempts")}
            >
              <span>{@usage.total_attempts}<small>STORED ATTEMPTS</small></span>
            </div>
            <p>Reservations remain separate from verified charges.</p>
          </section>
        </div>
        <Loom.Dashboard.UsageEvidence.contributors
          :if={Map.has_key?(@usage, :contributors)}
          page={@usage.contributors}
          base={@base}
          params={@params}
        />
        <details
          id="usage-notes"
          class="loom-evidence-disclosure"
          phx-mounted={JS.ignore_attributes("open")}
        >
          <summary>Accounting coverage and observation scope</summary>
          <p class="loom-muted" id="usage-coverage">
            {@usage.total_attempts} stored attempts: {@usage.verified_count} verified, {@usage.reserved_count} reserved, {@usage.unaccounted_count} without accounting, {@usage.released_count} released before dispatch, {@usage.denied_count} denied. {@usage.overrun_count} overruns; {@usage.correction_count} corrections across {@usage.corrected_count} attempts.
          </p>
          <p class="loom-muted" id="usage-freshness">
            Accounting read at
            <time datetime={iso(@usage.as_of_unix_ms)}>{timestamp(@usage.as_of_unix_ms)}</time>
            UTC.
            Includes failed, cancelled and superseded attempts of matching runs, regardless of when charges were recorded.
            Late receipts and corrections can change these totals.
          </p>
        </details>
      </div>
      <p class="loom-muted">
        Microunits use the host's denomination. Missing usage stays unknown; reservations are not charges.
        This is current accounting for runs created in the selected range, not spending during that period or remaining instance budget.
      </p>
    </section>
    """
  end

  defp usage_status(:query_limit_exceeded),
    do: "Usage history exceeds the attempt scan limit. Choose a narrower range."

  defp usage_status(:amount_limit_exceeded),
    do: "Usage exceeds the supported integer total. Choose a narrower range."

  defp usage_status(_), do: "The accounting snapshot is unavailable."

  attr(:inventory, :map, required: true)

  def executors(assigns) do
    ~H"""
    <section
      class="loom-panel loom-executors"
      id="executor-inventory"
      aria-label="Remote executor inventory"
    >
      <div class="loom-panel-title">
        <h2>Workers</h2><span>Authorized scope · current observations</span>
      </div>
      <p
        :if={@inventory.status != :available}
        class="loom-muted"
        role="status"
        id="executor-inventory-status"
      >
        {inventory_status(@inventory.status)}
      </p>
      <div :if={@inventory.status == :available}>
        <p class="loom-muted" id="executor-inventory-freshness">
          Host inventory: {label(@inventory.freshness)}. Reported at
          <time datetime={iso(@inventory.observed_at_unix_ms)}>{timestamp(
            @inventory.observed_at_unix_ms
          )}</time>
          UTC;
          read at
          <time datetime={iso(@inventory.as_of_unix_ms)}>{timestamp(@inventory.as_of_unix_ms)}</time>
          UTC.
          Reports expire after {duration(@inventory.stale_after_ms)}.
        </p>
        <p :if={@inventory.executors == []} class="loom-muted" id="executor-inventory-empty">
          No visible executors in this host report. This does not establish that no executors exist.
        </p>
        <div
          :if={@inventory.executors != []}
          class="loom-table-scroll"
          tabindex="0"
          role="region"
          aria-label="Remote executor observations"
        >
          <table class="loom-table" id="executor-inventory-table">
            <caption class="loom-sr-only">
              Host-reported executor health and capacity; independent of workflow filters
            </caption>
            <thead>
              <tr>
                <th>Worker</th><th>Current health</th><th>Connectivity</th><th>
                  Placement eligibility
                </th><th>Observation</th><th>Reported at (UTC)</th><th>
                  Reported active
                </th><th>Reported limit</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={executor <- @inventory.executors} data-executor={executor.executor_id}>
                <td><strong>{executor.name}</strong><small>{executor.executor_id}</small></td>
                <td>
                  <span class={"loom-badge health-#{executor.health}"}>{label(executor.health)}</span>
                  <small :if={executor.freshness != :fresh}>Last report: {label(
                    executor.reported_health
                  )}</small>
                </td>
                <td>{label(Map.get(executor, :connectivity, :unknown))}</td>
                <td>
                  <span :if={Map.get(executor, :eligible_operations) in [nil, :null]}>Unknown</span>
                  <span :if={Map.get(executor, :eligible_operations) == []}>No reported operations</span>
                  <small :for={
                    op <-
                      if(is_list(Map.get(executor, :eligible_operations)),
                        do: executor.eligible_operations,
                        else: []
                      )
                  }>{op.name} · {op.version}</small>
                  <small :if={
                    is_list(Map.get(executor, :capabilities)) && executor.capabilities != []
                  }>Capabilities: {Enum.join(executor.capabilities, ", ")}</small>
                </td>
                <td>{label(executor.freshness)}</td>
                <td>
                  <time datetime={iso(executor.observed_at_unix_ms)}>{timestamp(
                    executor.observed_at_unix_ms
                  )}</time>
                </td>
                <td>{metric(executor.active)}</td><td>{metric(executor.max_concurrency)}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
      <p class="loom-muted" id="executor-inventory-boundary">
        Host-reported health is separate from run outcomes and reservations. Workflow search, status and time range do not filter this inventory.
        Stale, future-dated or missing observations have unknown current health and capacity.
        Connectivity does not establish placement eligibility. Capabilities are host declarations, not proof of isolation or egress enforcement.
        Reported limits and activity may be shared with other scopes; they do not establish available slots or prove jobs have stopped.
      </p>
    </section>
    """
  end

  defp inventory_status(:not_configured),
    do: "The host has not configured executor observations. Remote health is unknown."

  defp inventory_status(:forbidden), do: "Executor inventory is not shared by host policy."

  defp inventory_status(:invalid_response),
    do:
      "The host returned an invalid or oversized executor report. Health and capacity are unknown."

  defp inventory_status(_),
    do: "Executor observations are unavailable. Health and capacity are unknown."

  attr(:history, :map, required: true)
  attr(:error, :atom, default: nil)

  attr(:compact, :boolean, default: false)

  def finish_history(assigns) do
    assigns =
      assign(
        assigns,
        :bars,
        if(assigns.history, do: finish_bars(assigns.history.buckets), else: [])
      )

    ~H"""
    <section class="loom-panel loom-history" id="finish-history" aria-label="Run finishes over time">
      <div class="loom-panel-title">
        <h2>Run finishes over time</h2><span>Finish time · all matching runs</span>
      </div>
      <p :if={@error} class="loom-muted" role="status" id="finish-history-error">
        {if @error == :query_limit_exceeded,
          do:
            "Finish-time results exceed the scan limit. Missing finish timestamps also count toward this limit.",
          else: "Finish-time data is unavailable. Check the UTC range and try again."} Totals are unknown. Creation-cohort data is shown separately.
      </p>
      <div :if={@history}>
        <div :if={!@compact} class="loom-stats">
          <div class="loom-stat" id="history-total">
            <span>Finished runs</span><strong>{@history.summary.total}</strong><small>Completed, failed, rejected or cancelled</small>
          </div>
          <div class="loom-stat" id="history-rate">
            <span>Finishes per hour</span><strong>{history_rate(@history.summary.finishes_per_hour)}</strong><small>Normalized over this interval</small>
          </div>
          <div class="loom-stat" id="history-failed">
            <span>Failed share</span><strong>{history_percent(
              @history.summary.failed_share_basis_points
            )}</strong><small>Failed / all placed finishes</small>
          </div>
          <div class="loom-stat" id="history-duration">
            <span>p95 time to finish</span><strong>{duration(@history.summary.duration.p95_ms)}</strong><small>{@history.summary.duration.known_count} known · {@history.summary.duration.unknown_count} unknown</small>
          </div>
        </div>
        <p class="loom-muted" id="history-range">
          Finished from
          <time datetime={iso(@history.from_unix_ms)}>{timestamp(@history.from_unix_ms)}</time>
          UTC
          up to
          <time datetime={iso(@history.before_unix_ms)}>{timestamp(@history.before_unix_ms)}</time>
          UTC (exclusive), including runs created earlier.
          Search and status filters apply. Snapshot at <time datetime={iso(@history.as_of_unix_ms)}>{timestamp(@history.as_of_unix_ms)}</time>.
        </p>
        <p :if={!@history.complete} class="loom-action-notice" role="status" id="history-coverage">
          {@history.unplaced_terminal_count} readable matching terminal runs have no valid finish timestamp.
          Their interval is unknown, so they are excluded from these buckets and totals.
        </p>
        <div class="loom-finish-legend">
          <span :for={status <- [:completed, :failed, :rejected, :cancelled]}><i class={"loom-finish-key finish-#{status}"}></i>{label(
            status
          )} {@history.summary.by_status[status]}</span>
        </div>
        <svg
          class="loom-finish-chart"
          viewBox="0 0 600 120"
          role="img"
          aria-labelledby="finish-chart-title"
        >
          <title id="finish-chart-title">
            Finished runs per time bucket; exact counts and durations are in Inspect time buckets.
          </title>
          <line x1="0" y1="110" x2="600" y2="110" class="loom-finish-axis" />
          <rect
            :for={bar <- @bars}
            x={bar.x}
            y={bar.y}
            width={bar.width}
            height={bar.height}
            class={"finish-#{bar.status}"}
          >
            <title>{bar.title}</title>
          </rect>
        </svg>
        <details id="finish-bucket-details" phx-mounted={JS.ignore_attributes("open")}>
          <summary>Inspect time buckets</summary>
          <div
            class="loom-table-scroll"
            tabindex="0"
            role="region"
            aria-label="Finish-time bucket table"
          >
            <table class="loom-table" id="finish-buckets">
              <caption class="loom-sr-only">
                Half-open UTC finish-time buckets with duration coverage
              </caption>
              <thead>
                <tr>
                  <th>From / before (UTC)</th><th>Completed</th><th>Failed</th><th>Rejected</th><th>
                    Cancelled
                  </th><th>Finishes / hour</th><th>Mean / p50 / p95 duration</th><th>
                    Known / unknown durations
                  </th>
                </tr>
              </thead>
              <tbody>
                <tr :for={bucket <- @history.buckets}>
                  <td>{iso(bucket.from_unix_ms)} / {iso(bucket.before_unix_ms)}</td>
                  <td>{bucket.by_status.completed}</td><td>{bucket.by_status.failed}</td><td>
                    {bucket.by_status.rejected}
                  </td><td>{bucket.by_status.cancelled}</td>
                  <td>{history_rate(bucket.finishes_per_hour)}</td><td>
                    {duration(bucket.duration.mean_ms)} / {duration(bucket.duration.p50_ms)} / {duration(
                      bucket.duration.p95_ms
                    )}
                  </td>
                  <td>{bucket.duration.known_count} / {bucket.duration.unknown_count}</td>
                </tr>
              </tbody>
            </table>
          </div>
        </details>
        <p class="loom-muted" id="history-semantics">
          Duration includes waiting since creation. Empty duration samples show —.
          These are current terminal outcomes: retry or continuation can change earlier buckets.
        </p>
      </div>
    </section>
    """
  end

  defp history_rate(value), do: :erlang.float_to_binary(value * 1.0, decimals: 1)
  defp history_percent(:null), do: "—"
  defp history_percent(value), do: :erlang.float_to_binary(value / 100, decimals: 2) <> "%"

  defp finish_bars(buckets) do
    peak = max(1, Enum.max(Enum.map(buckets, & &1.total)))
    width = 600 / length(buckets)

    Enum.flat_map(Enum.with_index(buckets), fn {bucket, index} ->
      {bars, _} =
        Enum.map_reduce([:completed, :failed, :rejected, :cancelled], 0, fn status, base ->
          count = bucket.by_status[status]
          height = count * 100 / peak

          bar = %{
            x: index * width + 1,
            y: 110 - base - height,
            width: max(1, width - 2),
            height: height,
            status: status,
            title:
              "#{iso(bucket.from_unix_ms)} to #{iso(bucket.before_unix_ms)}: #{label(status)} #{count}"
          }

          {bar, base + height}
        end)

      bars
    end)
  end

  attr(:execution, :map, required: true)

  def execution(assigns) do
    ~H"""
    <section class="loom-panel" id="execution-capacity" aria-label="Execution and local capacity">
      <div class="loom-panel-title">
        <h2>Execution and local capacity</h2><span>Selected cohort · all pages</span>
      </div>
      <p :if={@execution.status != :available} class="loom-muted" id="execution-limit" role="status">
        Execution details exceed the 10,000-step, 256-operation-version or response-size limit.
        Choose a narrower range or filter.
        Run totals remain available.
      </p>
      <div :if={@execution.status == :available}>
        <div class="loom-stats">
          <div class="loom-stat" id="executor-active">
            <span>Active local workers</span><strong>{metric(@execution.local.active)}</strong><small>Readable matching runs</small>
          </div>
          <div class="loom-stat" id="executor-queued">
            <span>Queued for local workers</span><strong>{metric(@execution.local.queued)}</strong><small>Readable matching runs</small>
          </div>
          <div class="loom-stat" id="executor-limit">
            <span>Shared worker limit</span><strong>{metric(@execution.local.max_workers)}</strong><small>{if @execution.local.limit_visible,
              do: "Entire host instance",
              else: "Not shared by host policy"}</small>
          </div>
          <div class="loom-stat" id="executor-gates">
            <span>Waiting for approval</span><strong>{@execution.waiting_gates}</strong><small>Gates use no worker slot</small>
          </div>
        </div>
        <p
          :if={@execution.local.status != :available}
          id="executor-unavailable"
          class="loom-muted"
          role="status"
        >
          Local worker observations are unavailable. — means unknown; stored step states remain visible.
        </p>
        <div :if={@execution.operations != []} class="loom-table-scroll">
          <table class="loom-table" id="executor-operations">
            <caption class="loom-sr-only">Operation versions and current step states</caption>
            <thead>
              <tr>
                <th>Operation / version</th><th>Local active / queued</th><th>Dependencies</th><th>
                  Ready / retrying
                </th><th>Running</th><th>Uncertain</th><th>Completed / failed / cancelled</th><th>
                  Unknown
                </th>
              </tr>
            </thead>
            <tbody>
              <tr :for={op <- @execution.operations}>
                <td><strong>{op.operation}</strong><small> v{op.operation_version}</small></td>
                <td>{metric(op.active_local)} / {metric(op.queued_local)}</td>
                <td>{op.by_status.waiting_dependencies}</td><td>
                  {op.by_status.ready} / {Map.get(op.by_status, :retry_waiting, 0)}
                </td><td>
                  {op.by_status.running}
                </td><td>{op.by_status.uncertain}</td>
                <td>{op.by_status.completed} / {op.by_status.failed} / {op.by_status.cancelled}</td><td>
                  {op.by_status.unknown}
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        <p :if={@execution.operations == []} class="loom-muted">
          No operation steps in the matching runs.
        </p>
        <p class="loom-muted" id="executor-freshness">
          Step states as of <time datetime={iso(@execution.as_of_unix_ms)}>{timestamp(@execution.as_of_unix_ms)}</time>.
          <span :if={@execution.local.status == :available}>Local workers observed at <time datetime={
            iso(@execution.local.as_of_unix_ms)
          }>{timestamp(@execution.local.as_of_unix_ms)}</time>.</span>
          Ready steps can still be awaiting admission. Local counts may differ from stored step states during transitions.
        </p>
        <.reservations reservations={@execution.outstanding_reservations} />
        <p class="loom-muted" id="executor-boundaries">
          Other runs can share the worker limit, so these counts do not show available slots.
          Remote worker health remains unknown here.
          A remote operation can keep its reservation after a local worker exits; inspect its run for evidence.
        </p>
      </div>
    </section>
    """
  end

  attr(:reservations, :map, required: true)

  def reservations(assigns) do
    ~H"""
    <section id="reservation-capacity" aria-label="Durable operation reservations">
      <div class="loom-panel-title">
        <h2>Durable operation reservations</h2><span>Selected cohort · all attempts</span>
      </div>
      <p
        :if={@reservations.status != :available}
        id="reservation-unavailable"
        class="loom-muted"
        role="status"
      >
        <span :if={@reservations.status == :query_limit_exceeded}>Reservation history exceeds the attempt scan limit. Choose a narrower range or filter.</span>
        <span :if={@reservations.status != :query_limit_exceeded}>Reservation data changed during this read. Waiting for a fresh observation.</span>
        Totals are unknown; run totals and local worker observations remain available.
      </p>
      <div :if={@reservations.status == :available}>
        <div class="loom-stats">
          <div class="loom-stat" id="reservations-held">
            <span>Held reservations</span><strong>{@reservations.held}</strong><small>Queued, running or unresolved</small>
          </div>
          <div class="loom-stat" id="reservations-released">
            <span>Released attempts</span><strong>{@reservations.released}</strong><small>Settled or never dispatched</small>
          </div>
          <div class="loom-stat" id="reservations-denied">
            <span>Not admitted</span><strong>{@reservations.denied}</strong><small>Capacity or budget refusal</small>
          </div>
          <div class="loom-stat" id="reservations-limit">
            <span>Shared outstanding limit</span><strong>{if @reservations.limit_kind == :unlimited,
              do: "Unlimited",
              else: metric(@reservations.max_outstanding)}</strong><small>{if @reservations.limit_kind ==
                                                                                :hidden,
                                                                              do:
                                                                                "Not shared by host policy",
                                                                              else:
                                                                                "Entire host instance"}</small>
          </div>
        </div>
        <p id="reservation-freshness" class="loom-muted">
          Held: {@reservations.held_by_state.queued} queued · {@reservations.held_by_state.running} running · {@reservations.held_by_state.uncertain} uncertain. {@reservations.total_attempts} stored attempts as of <time datetime={
            iso(@reservations.as_of_unix_ms)
          }>{timestamp(@reservations.as_of_unix_ms)}</time>.
          Retries retain earlier attempts. Released capacity does not mean usage was zero or remote cleanup is complete.
        </p>
      </div>
    </section>
    """
  end

  defp run_column(run, {id, _, field}) do
    value = Map.get(run, field)

    cond do
      id == "elapsed" -> duration(value)
      id in ~w(created updated finished deadline) -> timestamp(value)
      id in ~w(version policy) -> if(value in [nil, :null], do: "—", else: "v#{value}")
      true -> if(value in [nil, :null], do: "—", else: to_string(value))
    end
  end

  defp collection_reason(:suspended), do: "Inspect recovery evidence"
  defp collection_reason(:failed), do: "Inspect history for the cause"
  defp collection_reason(_), do: nil

  defp metric(:null), do: "—"
  defp metric(value), do: value

  attr(:run, :map, required: true)
  attr(:selected, :map, required: true)
  attr(:graph, :map, required: true)
  attr(:events, :list, required: true)
  attr(:base, :string, required: true)
  attr(:params, :map, required: true)
  attr(:event_more, :boolean, required: true)
  attr(:event_cursor, :integer, required: true)
  attr(:event_history, :map, required: true)
  attr(:event_cursor_reset, :boolean, default: false)

  attr(:evidence, :any, default: nil)
  attr(:evidence_error, :any, default: nil)
  attr(:activity, :any, default: nil)
  attr(:artifacts, :any, default: nil)
  attr(:inspection, :any, default: nil)
  attr(:approvals, :any, default: nil)
  attr(:measurements, :any, default: nil)
  attr(:timeline, :any, default: nil)
  attr(:spans, :any, default: nil)
  attr(:journal, :any, default: nil)

  attr(:failure_event, :any, default: nil)

  attr(:actions, :list, default: [])
  attr(:pending, :any, default: nil)

  def detail(assigns) do
    params = RunNavigation.selected(assigns.params, assigns.selected, assigns.evidence)

    assigns =
      assign(assigns,
        selection_params: assigns.params,
        params: params,
        tab: RunNavigation.tab(params)
      )

    ~H"""
    <div
      id="run-detail"
      phx-hook="LoomRun"
      data-run={@run.workflow_id}
      data-tab={@tab}
      data-execution-view={Loom.Dashboard.ExecutionTimeline.view(@params["execution_view"])}
      data-pane={@params["pane"]}
      data-selected-step={@selected.id}
      data-selected-attempt={@selection_params["attempt"]}
      data-selected-wait={@params["wait"]}
      data-selected-span={@selection_params["span"]}
      data-revision={@run.revision}
    >
      <Loom.Dashboard.ChildRuns.parent parent={@run[:parent_run]} base={@base} params={@params} />
      <header class="loom-run-header">
        <.link
          navigate={
            cond do
              @params["return_session"] == "1" -> Loom.Dashboard.Sessions.path(@base, @params)
              @params["return_inbox"] == "1" -> Loom.Dashboard.Attention.path(@base, @params)
              true -> Live.path(@base, RunNavigation.to_list(@params))
            end
          }
          class="loom-back"
        >{cond do
          @params["return_session"] == "1" -> "← Back to session"
          @params["return_inbox"] == "1" -> "← Back to inbox"
          true -> "← Back to runs"
        end}</.link>
        <div class="loom-heading loom-run-heading">
          <div>
            <p class="loom-eyebrow">RUN DETAIL</p><h1>{@run.name}</h1><p class="loom-mono">
              {@run.host_run_id}
            </p>
          </div><.badge status={@run.status} />
        </div>
        <Loom.Dashboard.Sessions.membership session={@run[:session]} base={@base} params={@params} />
        <.run_origin run={@run} base={@base} params={@params} />
        <.operator_actions
          run={@run}
          selected={@selected}
          actions={@actions}
          evidence={@evidence}
          pending={@pending}
        />
        <div class="loom-run-meta">
          <div><span>Created</span><strong>{timestamp(@run.created_at_unix_ms)}</strong></div><div>
            <span>Total elapsed</span><strong>{duration(@run.duration_ms)}</strong>
          </div><div>
            <span>Progress</span><strong>{count(@run.steps, [:completed])}<span> / {length(@run.steps)} steps</span></strong>
          </div><div><span>Definition</span><strong>v{@run.definition_version}</strong></div><div>
            <span>Policy</span><strong>v{@run.policy_version}</strong>
          </div>
        </div>
        <p class="loom-muted" id="run-timing-scope">
          Elapsed includes queueing, execution and waiting since creation; — means unavailable. Attempt timings are shown with their evidence.
        </p>
        <div
          :if={@run.status in [:waiting_for_approval, :suspended, :failed]}
          class={"loom-callout status-#{@run.status}"}
        >
          <.icon name="attention" /><div>
            <strong>{label(@run.status)}</strong><p>
              {if admission_held?(@run),
                do:
                  "Admission is paused. Review the held operation and current limits before resuming.",
                else: run_reason(@run.status, @failure_event)}
            </p>
            <.link
              :if={@run.status in [:waiting_for_approval, :suspended]}
              patch={
                Live.run_path(
                  @base,
                  @run.workflow_id,
                  @params
                  |> Map.put(
                    "tab",
                    if(@run.status == :waiting_for_approval, do: "decisions", else: "execution")
                  )
                  |> Map.put("pane", "inspector")
                )
              }
            >
              {if @run.status == :waiting_for_approval,
                do: "Review approvals",
                else: "Inspect execution"}
            </.link>
            <.link
              :if={@run.status == :failed}
              patch={Live.run_path(@base, @run.workflow_id,
          RunNavigation.keep(@params, ["step", "attempt"]) |> Map.put("tab", "execution") |> Map.put("history", "1") |>
          Map.put("event_after", if(@failure_event, do: @failure_event.sequence - 1, else: 0))
        ) <> if(@failure_event, do: "#event-#{@failure_event.sequence}", else: "#event-history")}
            >Inspect recorded history</.link>
          </div>
        </div>
      </header>
      <div class="loom-run-navigation">
        <nav id="run-tabs" class="loom-view-tabs" aria-label="Run views">
          <.link
            :for={{tab, name} <- RunNavigation.tabs()}
            id={"run-tab-#{tab}"}
            patch={Live.run_path(@base, @run.workflow_id, Map.put(@params, "tab", tab))}
            aria-current={if @tab == tab, do: "page"}
            class={[@tab == tab && "is-active"]}
          >{name}</.link>
        </nav>
        <.link
          id="run-updates"
          class="loom-text-link"
          hidden
          phx-mounted={JS.ignore_attributes("hidden")}
          patch={Live.run_path(@base, @run.workflow_id, @params |> Map.put("tab", "execution") |> Map.put("history", "1")) <> "#event-history"}
        >New run updates</.link>
      </div>
      <section id="run-execution" hidden={@tab != "execution"} aria-labelledby="run-tab-execution">
        <div id="run-execution-layout" class="loom-execution-layout">
          <section class="loom-panel loom-graph-panel loom-graph-pane">
            <div class="loom-panel-title">
              <h2>
                {if @params["execution_view"] == "timeline",
                  do: "Execution timeline",
                  else: "Workflow graph"} <span class="loom-count">{length(@run.steps)} steps</span>
              </h2>
              <nav class="loom-execution-switch" aria-label="Execution view">
                <.link
                  :for={{mode, name} <- [{"graph", "Graph"}, {"timeline", "Timeline"}]}
                  id={"execution-view-#{mode}"}
                  patch={
                    Live.run_path(
                      @base,
                      @run.workflow_id,
                      @selection_params
                      |> Map.put("step", @selected.id)
                      |> Map.put("execution_view", mode)
                    )
                  }
                  aria-current={
                    if Loom.Dashboard.ExecutionTimeline.view(@params["execution_view"]) == mode,
                      do: "true"
                  }
                  class="loom-button"
                >{name}</.link>
              </nav>
              <.link
                class="loom-button loom-mobile-pane"
                patch={Live.run_path(@base, @run.workflow_id, Map.put(@params, "pane", "inspector"))}
              >Inspect {@selected.id} →</.link>
            </div>
            <div
              id="workflow-graph"
              hidden={@params["execution_view"] == "timeline"}
              class="loom-graph"
              phx-hook="LoomGraph"
              data-run={@run.workflow_id}
              data-width={@graph.width}
              data-height={@graph.height}
            >
              <div class="loom-graph-controls" role="group" aria-label="Graph view">
                <button type="button" data-zoom="out" aria-label="Zoom out">−</button><span data-zoom-label>100%</span><button
                  type="button"
                  data-zoom="in"
                  aria-label="Zoom in"
                >+</button><button type="button" data-zoom="reset" aria-label="Fit graph">Fit</button>
              </div>
              <div
                class="loom-graph-viewport"
                data-viewport
                style={"width: #{@graph.width}px; height: #{@graph.height}px"}
              >
                <svg
                  class="loom-graph-edges"
                  width={@graph.width}
                  height={@graph.height}
                  aria-hidden="true"
                ><path
                  :for={edge <- @graph.edges}
                  d={edge.path}
                /></svg>
                <.link
                  :for={node <- @graph.nodes}
                  patch={
                    Live.run_path(
                      @base,
                      @run.workflow_id,
                      Map.merge(RunNavigation.keep(@params, ["event_after"]), %{
                        "step" => node.id,
                        "wait" => nil,
                        "tab" => "execution",
                        "pane" => "inspector"
                      })
                    )
                  }
                  class={[
                    "loom-node",
                    "status-#{node.status}",
                    @selected.id == node.id && "is-selected"
                  ]}
                  style={"left: #{node.x}px; top: #{node.y}px"}
                  aria-current={if @selected.id == node.id, do: "step", else: "false"}
                  data-step={node.id}
                >
                  <span class="loom-node-icon"><.icon name={to_string(node.kind)} /></span><div>
                    <strong>{node.id}</strong><span>{label(node.status)}</span>
                  </div><span class="loom-node-state">{if node.status == :completed,
                    do: "✓",
                    else: "•"}</span>
                </.link>
              </div>
              <span class="loom-graph-hint">Drag to pan · use + / − to zoom</span>
            </div>
            <Loom.Dashboard.ExecutionTimeline.panel
              :if={@params["execution_view"] == "timeline"}
              history={@timeline}
              spans={@spans}
              run={@run}
              selected={@selected}
              params={@selection_params}
              base={@base}
            />
          </section>

          <div class="loom-detail-grid">
            <section class="loom-panel loom-step-pane" id="step-inspector" data-scroll="inspector">
              <div class="loom-panel-title">
                <h2 id="step-inspector-title" tabindex="-1">
                  <.icon name={to_string(@selected.kind)} /> {@selected.id}
                </h2>
                <.badge status={@selected.status} />
              </div>
              <div class="loom-inspector">
                <.link
                  class="loom-button loom-mobile-pane"
                  id="back-to-graph"
                  patch={
                    Live.run_path(
                      @base,
                      @run.workflow_id,
                      Map.put(@selection_params, "pane", "graph")
                    )
                  }
                >← Back to {if @params["execution_view"] == "timeline", do: "timeline", else: "graph"}</.link>
                <p class="loom-step-reason">
                  {if admission_hold_for(@run, @selected),
                    do: "Admission paused before this operation was dispatched.",
                    else: step_reason(@selected)}
                </p>
                <.admission_hold run={@run} selected={@selected} base={@base} params={@params} />
                <.run_continuation run={@run} hold={admission_hold_for(@run, @selected)} />
                <section
                  :if={Map.has_key?(@selected, :repair)}
                  id="repair-policy"
                  class="loom-panel loom-reconciliation"
                >
                  <h3>Repair policy</h3>
                  <p>{repair_status(@selected.repair)}</p>
                  <dl>
                    <dt>Repair admissions</dt><dd>
                      {@selected.repair.repairs_used} of {@selected.repair.max_repairs}
                    </dd>
                    <dt>Consecutive unchanged assessments</dt><dd>
                      {if is_integer(@selected.repair.no_progress),
                        do: "#{@selected.repair.no_progress} of #{@selected.repair.max_no_progress}",
                        else: "Not assessed"}
                    </dd>
                    <dt>Evidence step</dt><dd>
                      <.link patch={
                        Live.run_path(
                          @base,
                          @run.workflow_id,
                          Map.merge(RunNavigation.keep(@params, []), %{
                            "step" => @selected.repair.evidence_step,
                            "tab" => "output"
                          })
                        )
                      }>
                        {@selected.repair.evidence_step}
                      </.link>
                    </dd>
                  </dl>
                  <p class="loom-muted">Original attempt limits, deadline and costs still apply.</p>
                  <details
                    :if={Map.has_key?(@selected.repair, :candidate_digest)}
                    id={"repair-progress-#{@run.workflow_id}-#{@selected.id}"}
                    phx-mounted={JS.ignore_attributes("open")}
                  >
                    <summary>Progress fingerprints</summary>
                    <dl>
                      <dt>Candidate</dt><dd class="loom-digest">
                        {@selected.repair.candidate_digest}
                      </dd>
                      <dt>Progress</dt><dd class="loom-digest">{@selected.repair.progress_digest}</dd>
                    </dl>
                  </details>
                </section>

                <div :if={@selected.kind == :gate} class="loom-gate-summary">
                  <h3>Approval gate</h3><p>
                    Review the exact candidate and policy evidence before deciding.
                  </p>
                  <.link
                    class="loom-button"
                    patch={
                      Live.run_path(@base, @run.workflow_id, Map.put(@params, "tab", "decisions"))
                    }
                  >Review approval →</.link>
                </div>
                <Loom.Dashboard.SpanTimeline.inspector
                  :if={@spans}
                  page={@spans}
                  params={@selection_params}
                />
                <.execution_evidence
                  :if={@selected.kind == :operation}
                  step={@selected}
                  journal={assigns[:journal]}
                  evidence={if @params["wait"] in [nil, ""], do: @evidence}
                  error={if @params["wait"] in [nil, ""], do: @evidence_error}
                  run={@run}
                  base={@base}
                  params={@params}
                />
                <Loom.Dashboard.ExecutionTimeline.inspector_waits
                  :if={@params["execution_view"] == "timeline"}
                  history={@timeline}
                  params={@params}
                  base={@base}
                  run={@run}
                  step={@selected}
                />
              </div>
            </section>
            <section id="run-history" class="loom-panel" aria-label="Run history">
              <div class="loom-panel-title">
                <h2>Run history</h2><span>Revision {@run.revision}</span>
              </div>
              <div id="event-history">
                <p :if={@event_history.truncated} id="event-retention-notice" role="status">
                  Earlier events have expired. Available history starts at event
                  #{@event_history.first_available_sequence}. Run state and recovery records are retained.
                </p>
                <p :if={@event_cursor_reset} id="event-cursor-notice" role="status">
                  The saved position is ahead of stored history. Showing available events.
                </p>
                <ol class="loom-timeline" tabindex="0" aria-label="Workflow events">
                  <li :for={event <- @events} id={"event-#{event.sequence}"}>
                    <span class="loom-timeline-dot"></span><div>
                      <strong>{event_name(event.type)}</strong><p>{event_description(event)}</p>
                      <.link
                        :if={event.type == "workflow_gate_decided"}
                        phx-click={JS.set_attribute({"open", ""}, to: "#approval-history > details")}
                        patch={
                          Loom.Dashboard.Approvals.decision_path(@base, @run, @params, event.sequence)
                        }
                      >
                        View approval record
                      </.link>
                      <details
                        :if={event.data["command_id"]}
                        id={"decision-details-#{@run.workflow_id}-#{event.sequence}"}
                        phx-mounted={JS.ignore_attributes("open")}
                        class="loom-audit-details"
                      >
                        <summary>Decision record</summary><.json_code value={event.data} />
                      </details><time datetime={iso(event.at_unix_ms)}>{timestamp(event.at_unix_ms)}
                      <span>· #{event.sequence}</span></time>
                    </div>
                  </li>
                </ol><div class="loom-pagination">
                  <span>Ordered by sequence</span><div>
                    <.link
                      :if={@params["event_after"] > 0}
                      patch={
                        Live.run_path(
                          @base,
                          @run.workflow_id,
                          Map.delete(
                            Map.drop(@params, ["id", "q", "status", "after", "cursor", "from", "to"]),
                            "event_after"
                          )
                        )
                      }
                      class="loom-button"
                    >First</.link><.link
                      :if={@event_more}
                      patch={
                        Live.run_path(
                          @base,
                          @run.workflow_id,
                          Map.put(
                            Map.drop(@params, ["id", "q", "status", "after", "cursor", "from", "to"]),
                            "event_after",
                            @event_cursor
                          )
                        )
                      }
                      class="loom-button"
                    >Next →</.link>
                  </div>
                </div>
              </div>
            </section>
          </div>
        </div>
      </section>
      <div :if={@tab in ["logs", "output", "usage"]} class="loom-evidence-selection">
        <span>Selected step:
        <strong>{@selected.id}</strong><span :if={@evidence}> · Attempt {@evidence.number}</span></span>
        <.link
          class="loom-button"
          patch={
            Live.run_path(
              @base,
              @run.workflow_id,
              @params |> Map.put("tab", "execution") |> Map.put("pane", "graph")
            )
          }
        >Change step or attempt</.link>
      </div>
      <section
        id="run-logs"
        class="loom-panel loom-tab-content"
        hidden={@tab != "logs"}
        aria-labelledby="run-tab-logs"
      >
        <h2>Attempt logs</h2><p class="loom-muted">
          Activity and captured logs for the selected attempt only.
        </p>
        <.attempt_empty :if={!@evidence} tab="logs" error={@evidence_error} />
        <.attempt_logs :if={@evidence} evidence={@evidence} activity={@activity} params={@params} />
      </section>
      <section
        id="run-output"
        class="loom-panel loom-tab-content"
        hidden={@tab != "output"}
        aria-labelledby="run-tab-output"
      >
        <h2>Result and verification</h2><p class="loom-muted">
          Artifacts and host-supplied evidence for the selected attempt.
        </p>
        <.attempt_empty :if={!@evidence} tab="output" error={@evidence_error} />
        <Loom.Dashboard.Output.panel
          :if={@evidence}
          evidence={@evidence}
          run={@run}
          inspection={@inspection}
          artifacts={@artifacts}
        />
      </section>
      <section id="run-decisions" hidden={@tab != "decisions"} aria-labelledby="run-tab-decisions">
        <section id="approval-review" class="loom-panel loom-tab-content">
          <h2>Approval review</h2>
          <p :if={@selected.kind != :gate} class="loom-muted">
            Select an approval gate to review its current candidate. Historical decisions remain available below.
          </p>
          <nav class="loom-candidate-links" aria-label="Approval gates">
            <.link
              :for={step <- @run.steps}
              :if={step.kind == :gate}
              class="loom-button"
              patch={
                Live.run_path(
                  @base,
                  @run.workflow_id,
                  Map.merge(RunNavigation.keep(@params, ["decision", "approval_after"]), %{
                    "tab" => "decisions",
                    "step" => step.id
                  })
                )
              }
            >{step.id}</.link>
          </nav>
          <p :if={!Enum.any?(@run.steps, &(&1.kind == :gate))} class="loom-muted">
            This workflow has no approval gates.
          </p>
          <div :if={Map.has_key?(@selected, :gate)} class="loom-gate-evidence">
            <Loom.Dashboard.Approvals.target run={@run} step={@selected} />
            <nav
              class="loom-candidate-links"
              aria-label="Candidate evidence"
              id="candidate-evidence-links"
            >
              <h3>Candidate evidence</h3>
              <.link
                :for={target <- Loom.Dashboard.Approvals.evidence_links(@run, @selected)}
                class="loom-button"
                patch={
                  Live.run_path(
                    @base,
                    @run.workflow_id,
                    Map.merge(RunNavigation.keep(@params, []), %{
                      "tab" => "output",
                      "step" => target.step,
                      "attempt" => target.attempt
                    })
                  ) <> "#attempt-inspection"
                }
              >
                Inspect {target.step} · recorded attempt
              </.link>
            </nav>
            <details
              id={"gate-evidence-#{@selected.gate.gate_id}"}
              class="loom-decision-evidence"
              phx-mounted={JS.ignore_attributes("open")}
            >
              <summary>Bound candidate and policy evidence</summary>
              <dl>
                <dt>Candidate fingerprint</dt><dd class="loom-digest">
                  {@selected.gate.candidate_digest}
                </dd>
                <dt>Evidence fingerprint</dt><dd class="loom-digest">
                  {@selected.gate.evidence_digest}
                </dd>
              </dl>
              <h3>Candidate</h3><.json_code value={@selected.gate.candidate} />
              <p :if={Map.get(@selected.gate, :candidate_omitted, false)} class="loom-muted">
                Candidate exceeds the inline display limit. Its digest identifies the full value.
              </p>
              <h3>Evidence</h3><.json_code value={@selected.gate.evidence} />
            </details>
          </div>

          <p :if={@selected.kind == :gate && !Map.has_key?(@selected, :gate)} class="loom-muted">
            Current candidate evidence is unavailable for this gate. Inspect its retained decisions below.
          </p>
        </section>
        <Loom.Dashboard.Approvals.panel
          :if={@approvals}
          state={@approvals}
          run={@run}
          base={@base}
          params={@params}
        />
      </section>
      <section id="run-usage" hidden={@tab != "usage"} aria-labelledby="run-tab-usage">
        <Loom.Dashboard.TokenUsage.workflow
          :if={@measurements}
          usage={@measurements}
          workflow_id={@run.workflow_id}
          base={@base}
          params={@params}
        />
        <section id="selected-usage" class="loom-panel loom-tab-content">
          <h2>Selected-attempt usage</h2>
          <.attempt_empty :if={!@evidence} tab="usage" error={@evidence_error} />
          <div :if={@evidence}>
            <Loom.Dashboard.TokenUsage.attempt
              :if={Map.has_key?(@evidence, :measurements)}
              report={@evidence.measurements}
            />
            <Loom.Dashboard.AttemptReport.panel
              :if={Map.has_key?(@evidence, :attempt_report)}
              report={@evidence.attempt_report}
              attempt_id={@evidence.attempt_id}
            />
            <Loom.Dashboard.ModelActivity.panel :if={@activity} activity={@activity} />
            <.operation_budget
              :if={Map.has_key?(@evidence, :budget)}
              budget={@evidence.budget}
            />
            <Loom.Dashboard.UsageEvidence.history
              :if={Map.has_key?(@evidence, :usage_history)}
              evidence={@evidence}
            />
          </div>
        </section>
      </section>
      <details
        id={"run-identity-#{@run.workflow_id}"}
        phx-mounted={JS.ignore_attributes("open")}
        class="loom-run-identity"
      >
        <summary>Run identity</summary><dl>
          <dt>Workflow</dt><dd>{@run.workflow_id}</dd><dt>Instance</dt><dd>{@run.instance_id}</dd><dt>
            Resource
          </dt><dd>{@run.scope.resource}</dd>
        </dl>
      </details>
    </div>
    """
  end

  attr(:tab, :string, required: true)
  attr(:error, :any, default: nil)

  def attempt_empty(assigns) do
    ~H"""
    <p class="loom-empty-evidence" role="status">
      {if @error,
        do: "The bookmarked attempt is unavailable. Choose an available attempt in Execution.",
        else: "No attempt #{@tab} to show. Choose an operation with a recorded attempt in Execution."}
    </p>
    """
  end

  attr(:step, :map, required: true)
  attr(:evidence, :any, default: nil)
  attr(:error, :any, default: nil)
  attr(:run, :map, required: true)
  attr(:base, :string, required: true)
  attr(:params, :map, required: true)
  attr(:journal, :any, default: nil)

  def execution_evidence(assigns) do
    ~H"""
    <div id="execution-evidence">
      <h3>
        Attempt timeline
        <span class="loom-count">{Map.get(@step, :attempt_count, length(@step.attempts))}</span>
      </h3>
      <p :if={@step.attempts == []} class="loom-muted">
        {case get_in(@step, [:repair, :status]) do
          :satisfied -> "No executor call was needed. Verified output was carried forward."
          :blocked -> "No repair attempt was started."
          _ -> "This step has not started."
        end}
      </p>
      <p :if={Map.get(@step, :attempt_count, 0) > length(@step.attempts)} class="loom-muted">
        Showing the latest {length(@step.attempts)} attempts.
        <.link patch={
          Live.run_path(
            @base,
            @run.workflow_id,
            Map.merge(@params, %{
              "execution_view" => "timeline",
              "timeline_cursor" => nil,
              "pane" => "graph",
              "tab" => "execution"
            })
          )
        }>Browse retained history →</.link>
      </p>
      <ol class="loom-attempt-list" aria-label="Execution attempts">
        <li :for={attempt <- @step.attempts}>
          <.link
            patch={
              Live.run_path(
                @base,
                @run.workflow_id,
                Map.merge(RunNavigation.keep(@params, ["event_after"]), %{
                  "step" => @step.id,
                  "wait" => nil,
                  "attempt" => attempt.attempt_id
                })
              )
            }
            class={[
              "loom-attempt-link",
              @evidence && @evidence.attempt_id == attempt.attempt_id && "is-selected"
            ]}
            aria-current={
              if @evidence && @evidence.attempt_id == attempt.attempt_id, do: "true", else: "false"
            }
          >
            <strong>Attempt {attempt.number}</strong><.badge status={attempt.status} />
            <span class="loom-mono">{duration(attempt.duration_ms)}</span>
          </.link>
        </li>
      </ol>
      <p :if={@error} role="status" class="loom-muted">
        This attempt is unavailable for the selected step. Select an attempt from the timeline.
      </p>

      <div :if={@evidence} id="attempt-evidence">
        <p
          :if={!Enum.any?(@step.attempts, &(&1.attempt_id == @evidence.attempt_id))}
          id="selected-older-attempt"
          class="loom-action-notice"
        >
          Inspecting retained attempt {@evidence.number} · <.badge status={@evidence.status} />
        </p>
        <dl class="loom-attempt-summary">
          <dt>Operation</dt><dd>
            {if @evidence.operation == :null, do: "—", else: @evidence.operation}
          </dd>
          <dt>Execution</dt><dd>{duration(@evidence.duration_ms)}</dd>
          <dt>Queue wait</dt><dd>{duration(queue_wait(@evidence))}</dd>
        </dl>
        <nav class="loom-evidence-shortcuts" aria-label="Selected attempt evidence">
          <.link
            :for={
              {tab, name} <- [{"logs", "Logs"}, {"output", "Output & evaluation"}, {"usage", "Usage"}]
            }
            class="loom-text-link"
            patch={Live.run_path(@base, @run.workflow_id, Map.put(@params, "tab", tab))}
          >{name} →</.link>
        </nav>
        <div
          :if={@evidence.status in [:failed, :uncertain, :denied]}
          class="loom-evidence-failure"
          role="status"
        >
          <strong>{label(@evidence.status)}</strong>
          <p>{failure_reason(@evidence)}</p>
        </div>
        <details
          id={"attempt-input-#{@run.workflow_id}-#{@evidence.attempt_id}"}
          phx-mounted={JS.ignore_attributes("open")}
          class="loom-evidence-input"
        >
          <summary>Input</summary>
          <.evidence_value evidence={@evidence} field={:input} />
        </details>
        <h3>Output</h3>
        <.evidence_value evidence={@evidence} field={:output} />
        <section
          :if={get_in(@evidence, [:retry, :status]) in [:retry, :superseded, :automatic_retry]}
          id="attempt-retry"
          class="loom-panel"
        >
          <h3>Retry history</h3>
          <p :if={@evidence.retry.status == :superseded}>
            This attempt was superseded by an authorized retry. Its outcome evidence and costs are retained.
          </p>
          <p :if={@evidence.retry.status == :retry}>
            This attempt retries <span class="loom-digest">{Map.get(@evidence.retry, :previous_attempt_id)}</span>.
          </p>
          <p :if={@evidence.retry.status == :automatic_retry}>
            This attempt failed and its step's retry policy scheduled attempt {Map.get(
              @evidence.retry,
              :next_attempt
            )} of {Map.get(@evidence.retry, :max_attempts)} after {duration(
              Map.get(@evidence.retry, :delay_ms)
            )}, not before {timestamp(Map.get(@evidence.retry, :not_before_unix_ms))}.
          </p>
        </section>
        <section :if={assigns[:journal] not in [nil, []]} id="attempt-journal" class="loom-panel">
          <h3>Calls</h3>
          <p>
            Recorded sub-steps of this step. Completed calls are reused by later attempts instead of running again.
          </p>
          <table class="loom-table">
            <thead>
              <tr>
                <th>Key</th><th>Effect</th><th>Status</th><th>Attempt</th><th>Reused</th><th>
                  Duration
                </th>
              </tr>
            </thead>
            <tbody>
              <tr :for={entry <- @journal}>
                <td><code>{entry.key}</code></td>
                <td>{label(entry.effect)}</td>
                <td>
                  {label(entry.status)}
                  <span :if={Map.get(entry, :tries, 0) > 0} class="loom-muted loom-call-retries">
                    · {retry_note(entry)}
                  </span>
                </td>
                <td><span class="loom-digest">{entry.attempt_id}</span></td>
                <td>{entry.reused_count}</td>
                <td>{journal_duration(entry)}</td>
              </tr>
            </tbody>
          </table>
        </section>
        <.operation_capacity :if={Map.has_key?(@evidence, :capacity)} capacity={@evidence.capacity} />
        <.remote_submission
          :if={Map.get(Map.get(@evidence, :submission, %{}), :dispatch) == :submit}
          submission={@evidence.submission}
        />
        <.recovery_evidence
          :if={
            Map.has_key?(@evidence, :reconciliation) and
              (@evidence.status == :uncertain or @evidence.reconciliation.status != :not_checked)
          }
          check={Map.get(@evidence, :reconciliation)}
        />

        <details
          id={"attempt-metadata-#{@evidence.attempt_id}"}
          phx-mounted={JS.ignore_attributes("open")}
        >
          <summary>Attempt identity and timing</summary>
          <dl class="loom-evidence-meta">
            <dt>Operation</dt><dd>
              {if @evidence.operation == :null, do: "—", else: @evidence.operation}<span :if={
                @evidence.operation_version != :null
              }> · v{@evidence.operation_version}</span>
            </dd>
            <dt>Effect</dt><dd>
              {if @evidence.effect == :null, do: "—", else: label(@evidence.effect)}
            </dd>
            <dt>Queued</dt><dd>
              <time datetime={iso(@evidence.queued_at_unix_ms)}>{timestamp(
                @evidence.queued_at_unix_ms
              )}</time>
            </dd>
            <dt>Started</dt><dd>
              <time datetime={iso(@evidence.started_at_unix_ms)}>{timestamp(
                @evidence.started_at_unix_ms
              )}</time>
            </dd>
            <dt>Finished</dt><dd>
              <time datetime={iso(@evidence.finished_at_unix_ms)}>{timestamp(
                @evidence.finished_at_unix_ms
              )}</time>
            </dd>
            <dt>Execution duration</dt><dd>{duration(@evidence.duration_ms)}</dd>
            <dt>Queue wait</dt><dd>{duration(queue_wait(@evidence))}</dd>
            <dt>Attempt ID</dt><dd class="loom-digest">{@evidence.attempt_id}</dd>
          </dl>
        </details>
      </div>
    </div>
    """
  end

  attr(:evidence, :map, required: true)
  attr(:activity, :any, default: nil)
  attr(:params, :map, required: true)

  def attempt_logs(assigns) do
    assigns = assign(assigns, :log_lines, log_lines(assigns.evidence, assigns.params["log_q"]))

    ~H"""
    <.live_activity :if={@activity} activity={@activity} params={@params} />
    <div
      :if={is_nil(@activity) || @activity.entries == [] || @evidence.log_captured_bytes > 0}
      id="captured-logs"
    >
      <h3>Captured logs</h3>
      <p class="loom-muted loom-log-scope">
        {if @evidence.log_truncated,
          do: "Showing only the end of the captured log.",
          else: "Showing the available captured excerpt."}
        {@evidence.log_excerpt_bytes} of {@evidence.log_captured_bytes} bytes · up to 16 KiB.
        Capture and redaction are supplied by the host; redaction status is unknown.
      </p>
      <form
        id="log-filters"
        phx-change="filter_logs"
        phx-submit="filter_logs"
        class="loom-filters loom-log-filters"
      >
        <label class="loom-search"><.icon name="search" /><span class="loom-sr-only">Search captured logs</span><input
          type="search"
          name="logs[q]"
          value={@params["log_q"]}
          placeholder="Search this excerpt…"
          phx-debounce="250"
          maxlength="128"
        /></label>
      </form>
      <p :if={@evidence.log_captured_bytes == 0} class="loom-muted">
        No captured logs for this attempt.
      </p>
      <p :if={!@evidence.log_text_available} class="loom-muted">
        Captured bytes are not valid UTF-8. Log text is unavailable.
      </p>
      <p
        :if={@evidence.log_captured_bytes > 0 && @evidence.log_text_available && @log_lines == []}
        class="loom-muted"
      >
        No matching lines in this excerpt.
      </p>
      <div
        :if={@log_lines != []}
        class="loom-log-lines"
        tabindex="0"
        role="region"
        aria-label="Captured log excerpt"
      >
        <div :for={{line, number} <- @log_lines} class="loom-log-line">
          <span aria-label={"Excerpt line #{number}"}>{number}</span><code>{line}</code>
        </div>
      </div>
      <p :if={@params["log_q"] != "" && @log_lines != []} class="loom-muted">
        {length(@log_lines)} matching lines in this excerpt.
      </p>
    </div>
    """
  end

  attr(:artifacts, :map, required: true)

  def artifact_links(assigns) do
    ~H"""
    <section id="attempt-artifacts" aria-label="Attempt artifacts">
      <h3>Artifacts</h3>
      <p :if={@artifacts.error} role="status" class="loom-muted">
        Artifact links are currently unavailable.
      </p>
      <p :if={!@artifacts.error && @artifacts.entries == []} class="loom-muted">
        No artifacts available for this attempt.
      </p>
      <ul :if={@artifacts.entries != []} class="loom-artifact-list">
        <li :for={artifact <- @artifacts.entries}>
          <.link :if={artifact.status == :available} href={artifact.path} class="loom-artifact-link">
            <span>{artifact.label}</span><span aria-hidden="true">↗</span>
          </.link>
          <div :if={artifact.status != :available} class="loom-artifact-unavailable">
            <span>{artifact.label}</span>
            <span class="loom-muted">{case artifact.status do
              :omitted -> "Omitted from this report"
              :expired -> "Expired"
              :unavailable -> "Currently unavailable"
            end}</span>
          </div>
          <details
            :if={
              artifact.status == :available && (artifact.byte_size != nil || artifact.sha256 != nil)
            }
            id={artifact.id}
            class="loom-artifact-metadata"
            phx-mounted={JS.ignore_attributes("open")}
          >
            <summary>File details</summary>
            <dl>
              <dt>Size</dt><dd>
                {if artifact.byte_size != nil, do: "#{artifact.byte_size} bytes", else: "Unknown"}
              </dd>
              <dt>SHA-256</dt><dd><code>{artifact.sha256 || "Unknown"}</code></dd>
            </dl>
          </details>
        </li>
      </ul>
    </section>
    """
  end

  attr(:activity, :map, required: true)
  attr(:params, :map, required: true)

  def live_activity(assigns) do
    query = String.downcase(assigns.params["activity_q"] || "")
    level = assigns.params["activity_level"] || ""

    rows =
      Enum.filter(assigns.activity.entries, fn entry ->
        (level == "" or to_string(entry.level) == level) and
          String.contains?(String.downcase(entry.text), query)
      end)

    assigns = assign(assigns, rows: rows)

    ~H"""
    <section
      id="live-activity"
      class="loom-activity"
      aria-label="Execution activity"
      phx-hook="LoomActivity"
      data-follow={to_string(!@activity.paused)}
    >
      <div class="loom-activity-heading">
        <h3>Live activity</h3>
        <button
          type="button"
          class="loom-button"
          id="toggle-activity"
          phx-click="toggle_activity"
          aria-pressed={to_string(@activity.paused)}
        >{if @activity.paused, do: "Resume following", else: "Pause activity"}</button>
      </div>
      <p class="loom-muted" role="status">
        {if @activity.paused, do: "Paused for inspection.", else: "Following activity."}
        {length(@activity.entries)} records shown · latest {@activity.page.retained_limit} retained per attempt.
      </p>
      <p :if={!@activity.page.capture_enabled} class="loom-muted">
        Activity capture is disabled by the host.
      </p>
      <p :if={@activity.gap || @activity.page.gap} class="loom-activity-warning" role="status">
        Some earlier activity is no longer retained. The available window may contain a gap.
      </p>
      <p :if={@activity.page.cursor_ahead} class="loom-activity-warning" role="status">
        The cursor is ahead of stored history. Reload to read the available activity.
      </p>
      <p :if={@activity.page.capture_limit_reached} class="loom-activity-warning" role="status">
        Capture stopped at the per-attempt limit of {@activity.page.capture_limit} records. Execution may continue.
      </p>
      <form
        id="activity-filters"
        phx-change="filter_activity"
        phx-submit="filter_activity"
        class="loom-filters loom-log-filters"
      >
        <label class="loom-search"><.icon name="search" /><span class="loom-sr-only">Search activity</span><input
          type="search"
          name="activity[q]"
          value={@params["activity_q"] || ""}
          maxlength="128"
          phx-debounce="250"
          placeholder="Search retained activity…"
        /></label>
        <label class="loom-select"><span>Level</span><select
          name="activity[level]"
          aria-label="Activity level"
        ><option value="">All levels</option><option
          :for={level <- ~w(debug info warning error)}
          value={level}
          selected={@params["activity_level"] == level}
        >
          {String.capitalize(level)}
        </option></select></label>
      </form>
      <p
        :if={@activity.paused && @activity.page.last_sequence > @activity.cursor}
        id="activity-unread"
        role="status"
        class="loom-activity-warning"
      >
        New activity is available. Resume following to read it.
      </p>
      <div
        class="loom-activity-entries"
        data-scroll="activity"
        tabindex="0"
        role="region"
        aria-label="Retained activity"
      >
        <article
          :for={entry <- @rows}
          id={"activity-#{entry.sequence}"}
          class="loom-activity-entry"
          data-sequence={entry.sequence}
        >
          <header>
            <span>#{entry.sequence}</span><time datetime={iso(entry.at_unix_ms)}>{timestamp(
              entry.at_unix_ms
            )}</time><span class={"loom-level-#{entry.level}"}>{label(entry.level)}</span>
          </header>
          <pre>{entry.text}</pre>
          <details
            :if={Map.get(entry, :metadata, %{}) != %{}}
            id={"activity-metadata-#{@activity.page.workflow_id}-#{@activity.page.attempt_id}-#{entry.sequence}"}
            phx-mounted={JS.ignore_attributes("open")}
          >
            <summary>Event metadata</summary><.json_code value={entry.metadata} />
          </details>
          <small>{if entry.redaction == :withheld,
            do: "Withheld by host",
            else: "Host redaction applied"}</small>
        </article>
      </div>
      <p :if={@rows == []} class="loom-muted">
        {if @activity.entries == [],
          do: "No activity captured yet.",
          else: "No matching records in this window."}
      </p>
    </section>
    """
  end

  attr(:evidence, :map, required: true)
  attr(:field, :atom, required: true)

  def evidence_value(assigns) do
    {available, omitted, digest} =
      case assigns.field do
        :input -> {:input_available, :input_omitted, :input_digest}
        :output -> {:output_available, :output_omitted, :output_digest}
      end

    assigns =
      assign(assigns,
        available: assigns.evidence[available],
        omitted: Map.get(assigns.evidence, omitted, false),
        digest: Map.get(assigns.evidence, digest),
        value: assigns.evidence[assigns.field]
      )

    ~H"""
    <.json_code :if={@available && !@omitted} value={@value} />
    <p :if={!@available} class="loom-muted">No {@field} captured for this attempt.</p>
    <p :if={@omitted} class="loom-muted">
      This value exceeds the 16 KiB inline limit. Its digest identifies the full value.
    </p>
    <p :if={@digest && @digest != :null} class="loom-digest">Digest: {@digest}</p>
    """
  end

  def log_lines(%{log_excerpt: log}, query) when is_binary(log) and log != "" do
    query = String.downcase(query || "")

    log
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.filter(fn {line, _} -> String.contains?(String.downcase(line), query) end)
  end

  def log_lines(_, _), do: []

  defp failure_reason(%{output_available: true, output: %{"reason" => reason}})
       when is_binary(reason), do: reason

  defp failure_reason(%{status: :denied, budget: %{status: :denied, reason: reason}}),
    do: "Not dispatched. " <> Loom.Dashboard.Actions.error(reason)

  defp failure_reason(%{status: :denied, capacity: %{reason: :outstanding_limit_reached}}),
    do: "Not dispatched: the outstanding operation limit was reached."

  defp failure_reason(%{status: :uncertain}),
    do: "This attempt did not confirm completion. Review the latest recovery evidence."

  defp failure_reason(_),
    do: "No structured failure reason was captured. Inspect the output and workflow events."

  attr(:budget, :map, required: true)

  def operation_budget(assigns) do
    assigns =
      assign(
        assigns,
        :budget,
        Map.merge(
          %{
            reserved_microunits: :null,
            limit_at_admission: "Not configured",
            workflow_limit: "Not configured"
          },
          assigns.budget
        )
      )

    ~H"""
    <section
      id="operation-budget"
      class="loom-panel loom-reconciliation"
      aria-label="Operation budget"
    >
      <h3>Operation budget</h3>
      <p class="loom-muted">
        Selected attempt · host budget microunits. Token reports and reservations are separate from verified charges.
      </p>
      <p role="status">{budget_message(@budget)}</p>
      <dl>
        <dt>Reservation at admission</dt><dd>
          {if @budget.reserved_microunits == :null,
            do: "Not configured",
            else: @budget.reserved_microunits}
        </dd>
        <dt>Verified usage</dt><dd>
          {if @budget.usage_microunits == :null,
            do: "Unknown",
            else: "#{@budget.usage_microunits} microunits"}
        </dd>
        <dt :if={Map.get(@budget, :correction_count, 0) > 0}>Initial verified usage</dt>
        <dd :if={Map.get(@budget, :correction_count, 0) > 0}>
          {if Map.get(@budget, :original_usage_microunits, :null) == :null,
            do: "Unknown",
            else: "#{@budget.original_usage_microunits} microunits"}
        </dd>
        <dt :if={Map.get(@budget, :correction_count, 0) > 0}>Accepted corrections</dt>
        <dd :if={Map.get(@budget, :correction_count, 0) > 0}>
          {@budget.correction_count} · effective charge shown above
        </dd>
        <dt>Instance limit at admission</dt><dd>{@budget.limit_at_admission}</dd>
        <dt>Workflow limit</dt><dd>{@budget.workflow_limit}</dd>
      </dl>
      <p :if={@budget.status == :reserved} class="loom-muted">
        Unverified usage keeps the budget reserved, even after the operation finishes.
      </p>
    </section>
    """
  end

  defp budget_message(%{status: :reserved}),
    do: "Budget remains reserved until usage is verified."

  defp budget_message(%{status: :released}),
    do: "The attempt was not dispatched. Its budget reservation was released."

  defp budget_message(%{status: :settled}),
    do: "Verified usage was charged once and the unused reservation released."

  defp budget_message(%{status: :overrun}),
    do: "Verified usage exceeded the reservation. The full amount is charged against the budget."

  defp budget_message(%{reason: :instance_budget_exhausted}),
    do: "The instance budget cannot cover this reservation. The attempt was not dispatched."

  defp budget_message(%{reason: :workflow_budget_exhausted}),
    do: "The workflow budget cannot cover this reservation. The attempt was not dispatched."

  defp budget_message(%{reason: :budget_history_unknown}),
    do:
      "Earlier work has no budget evidence. Admission is blocked until its accounting is resolved."

  defp budget_message(_),
    do: "The host has not configured a budget reservation for this operation."

  attr(:capacity, :map, required: true)

  def operation_capacity(assigns) do
    ~H"""
    <section
      id="operation-capacity"
      class="loom-panel loom-reconciliation"
      aria-label="Operation capacity"
    >
      <h3>Operation capacity</h3>
      <p role="status">{capacity_message(@capacity)}</p>
      <p :if={@capacity.limit_at_admission != :null}>
        Outstanding operation limit at admission: <strong>{@capacity.limit_at_admission}</strong>
      </p>
      <p :if={@capacity.status == :held} class="loom-muted">
        This reservation remains while queued or while the outcome is unresolved, even after a local worker stops.
      </p>
    </section>
    """
  end

  defp capacity_message(%{reason: :budget_denied}),
    do: "No operation reservation was created because budget admission was denied."

  defp capacity_message(%{status: :denied}),
    do: "The outstanding operation limit was reached. This attempt was not dispatched."

  defp capacity_message(%{status: :held}), do: "One operation reservation is held."

  defp capacity_message(%{reason: :not_dispatched}),
    do: "No operation reservation is held. This attempt was not dispatched."

  defp capacity_message(_), do: "The operation settled and its reservation was released."

  attr(:submission, :map, required: true)

  def remote_submission(assigns) do
    ~H"""
    <section
      id="remote-submission"
      class="loom-panel loom-reconciliation"
      aria-label="Remote submission"
    >
      <h3>Remote submission</h3>
      <p role="status">{submission_message(@submission.status)}</p>
      <p :if={@submission.handle_available}>A verified work reference is available to the host.</p>
      <p :if={@submission.outcome != :null}>
        Outcome at confirmation: <strong>{label(@submission.outcome)}</strong>
      </p>
      <p class="loom-muted">
        Remote work may continue after the local submission ends. Check outcome to inspect current evidence.
        Submission is not repeated automatically.
      </p>
    </section>
    """
  end

  defp submission_message(:acknowledged), do: "The host acknowledged the submission."

  defp submission_message(:recovered),
    do: "The host recovered the work reference."

  defp submission_message(_),
    do: "No confirmed submission response was recorded. The remote outcome is unknown."

  attr(:check, :map, required: true)

  def recovery_evidence(assigns) do
    ~H"""
    <section
      id="attempt-reconciliation"
      class="loom-panel loom-reconciliation"
      aria-label={if Map.get(@check, :usage_only, false), do: "Usage check", else: "Outcome check"}
    >
      <h3>{if Map.get(@check, :usage_only, false), do: "Usage check", else: "Outcome check"}</h3>
      <p :if={Map.get(@check, :cancellation_requested_at_unix_ms, :null) != :null}>
        External cancellation requested <time datetime={iso(@check.cancellation_requested_at_unix_ms)}>{timestamp(@check.cancellation_requested_at_unix_ms)}</time>.
        A request alone does not prove the operation stopped.
      </p>
      <p role="status">{reconciliation_message(@check)}</p>
      <p :if={@check.outcome != :null}>
        Last observed outcome: <strong>{label(@check.outcome)}</strong>
      </p>
      <p :if={@check.checked_at_unix_ms != :null} class="loom-muted">
        Checked
        <time datetime={iso(@check.checked_at_unix_ms)}>{timestamp(@check.checked_at_unix_ms)}</time>
      </p>
      <p :if={not Map.get(@check, :usage_only, false)} class="loom-muted">
        Recovery records evidence from the host. It does not restart the attempt or resume this run.
        External cleanup is not tracked here.
      </p>
    </section>
    """
  end

  defp reconciliation_message(%{usage_only: true, status: :checking}),
    do: "The host is checking usage evidence."

  defp reconciliation_message(%{usage_only: true, status: :checked}),
    do: "The usage check finished. See the budget panel for verified usage."

  defp reconciliation_message(%{usage_only: true}),
    do: "Usage verification did not finish. The accepted operation outcome is unchanged."

  defp reconciliation_message(%{status: :checking, action: :cancel_effect}),
    do: "The host is processing the cancellation request. The outcome is not yet confirmed."

  defp reconciliation_message(%{status: :interrupted, action: :cancel_effect}),
    do:
      "The cancellation response was interrupted by a restart. Check the outcome; the request will not be sent again."

  defp reconciliation_message(%{status: :failed, action: :cancel_effect}),
    do:
      "No verified cancellation response was accepted. Check the outcome; the external operation may still be running."

  defp reconciliation_message(%{status: :checking}),
    do: "The host is checking the original operation."

  defp reconciliation_message(%{status: :checked}),
    do: "The host's observation has been recorded."

  defp reconciliation_message(%{status: :interrupted}),
    do: "The check was interrupted by a restart. Its outcome is unknown; a new check is required."

  defp reconciliation_message(%{status: :failed, error: :forbidden}),
    do: "Current host permission did not allow this evidence to be accepted."

  defp reconciliation_message(%{status: :failed, error: :inspection_timeout}),
    do: "The host did not respond in time. The attempt remains unresolved."

  defp reconciliation_message(%{status: :failed}),
    do: "The host could not supply valid evidence. The attempt remains unresolved."

  defp reconciliation_message(%{supported: false}),
    do: "The host has not enabled outcome checks for this attempt."

  defp reconciliation_message(%{checks: checks, limit: limit}) when checks >= limit,
    do: "This attempt has reached its outcome check limit."

  defp reconciliation_message(_),
    do: "No outcome check has been recorded. An authorized operator can request one."

  defp admission_held?(run), do: get_in(run, [:admission_hold, :holds]) not in [nil, []]

  defp admission_hold_for(run, selected),
    do: Enum.find(get_in(run, [:admission_hold, :holds]) || [], &(&1.step_id == selected.id))

  defp hold_limit_view(%{current_reason: :outstanding_limit_reached}), do: "execution"

  defp hold_limit_view(%{current_reason: reason})
       when reason in [
              :instance_budget_exhausted,
              :workflow_budget_exhausted,
              :budget_history_unknown,
              :reservation_not_configured
            ],
       do: "usage"

  defp hold_limit_view(%{kind: :capacity_blocked}), do: "execution"
  defp hold_limit_view(_), do: "usage"

  attr(:run, :map, required: true)
  attr(:selected, :map, required: true)
  attr(:base, :string, required: true)
  attr(:params, :map, required: true)

  def admission_hold(assigns) do
    hold = admission_hold_for(assigns.run, assigns.selected)

    assigns = assign(assigns, :hold, hold)

    ~H"""
    <section :if={@hold} id="admission-hold" class="loom-panel loom-reconciliation">
      <h3>{Loom.Dashboard.Attention.label(@hold.kind)}</h3>
      <p>
        This operation was held before dispatch. Changing a limit does not resume work automatically.
      </p>
      <dl>
        <dt>Held since</dt><dd>{timestamp(@hold.since_unix_ms)}</dd>
        <dt>Attempt</dt><dd class="loom-digest">{@hold.attempt_id}</dd>
        <dt>Admission reason</dt><dd>{Loom.Dashboard.Actions.error(@hold.reason)}</dd>
      </dl>
      <p :if={@hold.current_reason == :ready}>
        Current limits allow admission. Choose Resume when available; admission is checked again before dispatch.
      </p>
      <p :if={@hold.current_reason != :ready and @hold.current_reason != @hold.reason}>
        Current blocker: {Loom.Dashboard.Actions.error(@hold.current_reason)}
      </p>
      <.link
        id="admission-hold-limits"
        navigate={
          if hold_limit_view(@hold) == "execution",
            do:
              Loom.Dashboard.Resources.execution_path(
                @base,
                Map.put(Map.take(@params, ["workspace"]), "resource_tab", "capacity")
              ),
            else: Live.path(@base, Map.put(Map.take(@params, ["workspace"]), "view", "usage"))
        }
        class="loom-button"
      >Review limits →</.link>
    </section>
    """
  end

  attr(:run, :map, required: true)
  attr(:hold, :any, default: nil)

  def run_continuation(assigns) do
    ~H"""
    <div
      :if={@run.status == :suspended && Map.has_key?(@run, :continuation)}
      id="workflow-continuation"
      class="loom-panel"
    >
      <h2>Workflow continuation</h2>
      <p :if={@run.continuation.eligible}>
        Completed work is verified. The remaining {@run.continuation.pending_steps} steps can continue with host authorization.
      </p>
      <p :if={get_in(@run, [:continuation, :retry, :eligible]) == true}>
        One operation has verified retry-safe evidence. Select that attempt to review a retry.
      </p>
      <p :if={
        not @run.continuation.eligible and get_in(@run, [:continuation, :retry, :eligible]) != true and
          not (is_map(@hold) and @run.continuation.reason in [@hold.reason, @hold.current_reason])
      }>
        {Loom.Dashboard.Actions.error(@run.continuation.reason)}
      </p>
      <p class="loom-muted">
        Operation attempts so far: {@run.continuation.attempts_used}. The original deadline and budget still apply.
      </p>
    </div>
    <div
      :if={get_in(@run, [:continuation, :retry_schedule, :status]) not in [nil, :not_scheduled]}
      id="retry-schedule"
      class="loom-panel"
    >
      <h2>Retry schedule</h2>
      <p>{schedule_description(@run.continuation.retry_schedule.status)}</p>
      <dl>
        <dt>Not before</dt><dd>{timestamp(@run.continuation.retry_schedule.not_before_unix_ms)}</dd>
        <dt>Step</dt><dd>{@run.continuation.retry_schedule.step_id}</dd>
        <dt>Original attempt</dt><dd class="loom-digest">
          {@run.continuation.retry_schedule.attempt_id}
        </dd>
      </dl>
      <p :if={Map.has_key?(@run.continuation.retry_schedule, :reason)}>
        {Loom.Dashboard.Actions.error(@run.continuation.retry_schedule.reason)}
      </p>
    </div>
    """
  end

  attr(:run, :map, required: true)
  attr(:base, :string, required: true)
  attr(:params, :map, required: true)

  # Where this run came from and whether an operator paused it.
  def run_origin(assigns) do
    assigns =
      assign(assigns,
        pause: present(assigns.run[:pause]),
        started_by: present(assigns.run[:started_by]),
        rewound_from: present(assigns.run[:rewound_from]),
        questions: assigns.run[:questions] || [],
        scores: assigns.run[:scores] || []
      )

    ~H"""
    <div
      :if={@pause || @started_by || @rewound_from || @questions != [] || @scores != []}
      class="loom-run-origin"
      id="run-origin"
    >
      <div :if={@questions != []} id="run-questions" class="loom-callout">
        <strong>Waiting for an answer</strong>
        <ul>
          <li :for={q <- @questions} id={"question-#{q.step_id}-#{q.key}"}>
            <.link patch={Live.run_path(@base, @run.workflow_id, %{"step" => q.step_id})}>
              {q.step_id}
            </.link>
            asks {question_text(q.question)}, since {timestamp(q.asked_at_unix_ms)}
          </li>
        </ul>
      </div>
      <div :if={@scores != []} id="run-scores">
        <strong>Scores</strong>
        <ul>
          <li :for={s <- @scores} id={"score-#{s.score_id}"}>
            {s.name} <strong>{s.value}</strong>
            by {score_source(s.source)}<span :if={is_binary(Map.get(s, :comment))}>: {s.comment}</span>
          </li>
        </ul>
      </div>
      <p :if={@pause} id="run-paused" class="loom-callout status-paused">
        <strong>Paused</strong>
        by {@pause.actor_id} at {timestamp(@pause.paused_at_unix_ms)}: {@pause.reason}
      </p>
      <p :if={@started_by} id="run-started-by">
        Started detached by
        <.link navigate={Live.run_path(@base, @started_by.workflow_id, %{})}>{@started_by.workflow_id}</.link>
        (step {@started_by.step_id}, {@started_by.key}); it outlives that run.
      </p>
      <p :if={@rewound_from} id="run-rewound-from">
        {if Map.has_key?(@rewound_from, :forked_at_unix_ms), do: "Forked from", else: "Rewound from"}
        <.link navigate={Live.run_path(@base, @rewound_from.workflow_id, %{})}>{@rewound_from.workflow_id}</.link>
        at step {@rewound_from.step_id}<span :if={Map.get(@rewound_from, :corrected_inputs, []) != []}>, with corrected input for {Enum.join(@rewound_from.corrected_inputs, ", ")}</span>.
      </p>
    </div>
    """
  end

  defp score_source(%{actor_id: actor}), do: actor
  defp score_source(%{step_id: step}), do: "step #{step}"
  defp score_source(_), do: "unknown"

  defp present(value) when is_map(value), do: value
  defp present(_), do: nil

  attr(:run, :map, required: true)
  attr(:selected, :map, required: true)
  attr(:actions, :list, required: true)
  attr(:evidence, :any, default: nil)
  attr(:pending, :any, default: nil)

  def operator_actions(assigns) do
    ~H"""
    <section :if={@actions != [] || @pending} class="loom-operator-actions" aria-label="Run actions">
      <div :if={is_nil(@pending)} class="loom-action-buttons">
        <button
          :for={action <- @actions}
          type="button"
          id={"action-#{action}"}
          class={"loom-button loom-action-#{action}"}
          phx-click="begin_action"
          phx-value-action={action}
          phx-value-revision={@run.revision}
          phx-value-step={@selected.id}
          phx-value-attempt={@evidence && @evidence.attempt_id}
        >
          {if (action == :reconcile and @evidence) &&
                Map.get(Map.get(@evidence, :budget, %{}), :usage_check_available, false),
              do: "Check usage",
              else: action_label(action)}
        </button>
      </div>
      <div :if={@pending} class="loom-panel loom-confirmation" id="action-confirmation">
        <h2
          id="action-confirmation-title"
          tabindex="-1"
          phx-mounted={Phoenix.LiveView.JS.focus(to: "#action-confirmation-title")}
        >
          {if Map.get(@pending, :usage_only, false),
            do: "Check usage",
            else: action_label(@pending.action)} — confirm
        </h2>
        <p>
          {if Map.get(@pending, :usage_only, false),
            do:
              "Inspect the host’s usage receipt for this attempt. This does not rerun work or change its accepted outcome.",
            else: action_explanation(@pending.action)}
        </p>
        <dl>
          <dt>Run</dt><dd>{@pending.run_name}</dd>
          <dt :if={@pending.action not in [:cancel, :pause, :unpause, :resume, :cancel_retry]}>
            Step
          </dt><dd :if={@pending.action not in [:cancel, :pause, :unpause, :resume, :cancel_retry]}>
            {@pending.step_id}
          </dd>
          <dt :if={@pending.action == :resume}>Remaining steps</dt>
          <dd :if={@pending.action == :resume}>{@pending.continuation.pending_steps}</dd>
          <dt :if={@pending.action == :schedule_retry}>Not before</dt>
          <dd :if={@pending.action == :schedule_retry}>
            {timestamp(@pending.command.not_before_unix_ms)}
          </dd>
          <dt :if={@pending.action == :cancel_retry}>Schedule</dt>
          <dd :if={@pending.action == :cancel_retry} class="loom-digest">
            {@pending.command.schedule_command_id}
          </dd>
          <dt :if={Map.has_key?(@pending.command, :expected_revision)}>Reviewed revision</dt>
          <dd :if={Map.has_key?(@pending.command, :expected_revision)}>
            {@pending.command.expected_revision}
          </dd>
          <dt :if={@pending.action in [:reconcile, :cancel_effect, :retry, :schedule_retry]}>
            Attempt
          </dt>
          <dd
            :if={@pending.action in [:reconcile, :cancel_effect, :retry, :schedule_retry]}
            class="loom-digest"
          >
            {@pending.command.attempt_id}
          </dd>
          <dt :if={@pending.action in [:approve, :reject]}>Candidate digest</dt>
          <dd :if={@pending.action in [:approve, :reject]} class="loom-digest">
            {@pending.command.candidate_digest}
          </dd>
          <dt :if={@pending.action in [:approve, :reject]}>Evidence digest</dt>
          <dd :if={@pending.action in [:approve, :reject]} class="loom-digest">
            {@pending.command.evidence_digest}
          </dd>
        </dl>
        <p
          :if={
            @run.revision != Map.get(@pending.command, :expected_revision, @run.revision) &&
              is_nil(@pending.prepared)
          }
          class="loom-action-notice"
        >
          This run changed since you selected the action. Go back and review its current state.
        </p>
        <form
          id="confirm-action"
          phx-submit="confirm_action"
          aria-labelledby="action-confirmation-title"
        >
          <label :if={@pending.action in [:cancel, :pause, :unpause]} for="cancellation-reason">
            {if @pending.action == :cancel, do: "Cancellation reason", else: "Reason"}
          </label>
          <textarea
            :if={@pending.action in [:cancel, :pause, :unpause]}
            id="cancellation-reason"
            name="action[reason]"
            required
            maxlength="4096"
            rows="2"
            readonly={not is_nil(@pending.prepared)}
          >{if @pending.prepared, do: @pending.prepared.reason, else: ""}</textarea>
          <fieldset :if={@pending.action == :resolve_step} class="loom-resolve-step">
            <label for="resolve-outcome">Outcome</label>
            <select
              id="resolve-outcome"
              name="action[outcome]"
              disabled={not is_nil(@pending.prepared)}
            >
              <option value="completed">Completed, with this output</option>
              <option value="skipped">Skipped</option>
            </select>
            <label for="resolve-output">Output (JSON; empty for null)</label>
            <textarea
              id="resolve-output"
              name="action[output]"
              maxlength="65536"
              rows="3"
              readonly={not is_nil(@pending.prepared)}
            ></textarea>
            <label for="resolve-reason">Reason</label>
            <textarea
              id="resolve-reason"
              name="action[reason]"
              required
              maxlength="4096"
              rows="2"
              readonly={not is_nil(@pending.prepared)}
            >{if @pending.prepared, do: @pending.prepared.reason, else: ""}</textarea>
          </fieldset>
          <fieldset :if={@pending.action == :score_run} class="loom-score-run">
            <label for="score-name">Score name</label>
            <input
              id="score-name"
              name="action[name]"
              required
              maxlength="256"
              placeholder="quality"
              value={if @pending.prepared, do: @pending.prepared.name, else: ""}
              readonly={not is_nil(@pending.prepared)}
            />
            <label for="score-value">Value (a number, such as 0.8)</label>
            <input
              id="score-value"
              name="action[value]"
              required
              inputmode="decimal"
              value={if @pending.prepared, do: to_string(@pending.prepared.value), else: ""}
              readonly={not is_nil(@pending.prepared)}
            />
            <label for="score-comment">Comment (optional)</label>
            <textarea
              id="score-comment"
              name="action[comment]"
              maxlength="1024"
              rows="2"
              readonly={not is_nil(@pending.prepared)}
            >{if @pending.prepared, do: Map.get(@pending.prepared, :comment, ""), else: ""}</textarea>
          </fieldset>
          <fieldset :if={@pending.action == :reschedule_timer} class="loom-reschedule-timer">
            <label for="reschedule-delay">Fire in seconds (0: now)</label>
            <input
              id="reschedule-delay"
              name="action[delay_seconds]"
              type="number"
              min="0"
              max="31536000"
              value={if @pending.prepared, do: div(@pending.prepared.delay_ms, 1000), else: "0"}
              readonly={not is_nil(@pending.prepared)}
            />
            <label for="reschedule-reason">Reason</label>
            <textarea
              id="reschedule-reason"
              name="action[reason]"
              required
              maxlength="4096"
              rows="2"
              readonly={not is_nil(@pending.prepared)}
            >{if @pending.prepared, do: @pending.prepared.reason, else: ""}</textarea>
          </fieldset>
          <fieldset :if={@pending.action == :answer} class="loom-answer">
            <p>The step asks:</p>
            <.json_code value={@pending.question.question} />
            <p :if={@pending.question.answer_schema != :null}>The answer must match:</p>
            <.json_code
              :if={@pending.question.answer_schema != :null}
              value={@pending.question.answer_schema}
            />
            <p>Waits until {timestamp(@pending.question.deadline_unix_ms)}.</p>
            <label for="answer-value">Answer (JSON)</label>
            <textarea
              id="answer-value"
              name="action[answer]"
              required
              maxlength="65536"
              rows="3"
              readonly={not is_nil(@pending.prepared)}
            ></textarea>
          </fieldset>
          <label :if={@pending.action == :rewind} for="rewind-input">
            Corrected input for this step (JSON, optional)
          </label>
          <textarea
            :if={@pending.action == :rewind}
            id="rewind-input"
            name="action[input]"
            maxlength="65536"
            rows="4"
            placeholder="Leave empty to rerun with the recorded input"
            readonly={not is_nil(@pending.prepared)}
          >{rewind_input(@pending.prepared)}</textarea>
          <div class="loom-action-buttons">
            <button type="button" class="loom-button" phx-click="dismiss_action">Go back</button>
            <button
              type="submit"
              class={"loom-button loom-action-#{@pending.action}"}
              phx-disable-with="Submitting…"
              disabled={
                @run.revision != Map.get(@pending.command, :expected_revision, @run.revision) &&
                  is_nil(@pending.prepared)
              }
            >
              {if @pending.prepared,
                do: "Retry confirmation",
                else:
                  if(Map.get(@pending, :usage_only, false),
                    do: "Confirm usage check",
                    else: "Confirm " <> action_word(@pending.action)
                  )}
            </button>
          </div>
        </form>
      </div>
    </section>
    """
  end

  defp schedule_description(:scheduled),
    do:
      "Waiting until the displayed time. The schedule survives restart and rechecks authority, retry-safe evidence and limits before starting."

  defp schedule_description(:cancelled),
    do: "Cancelled before activation. This schedule will not start an attempt."

  defp schedule_description(:started),
    do: "The schedule was consumed. Review the attempt history for its execution outcome."

  defp schedule_description(:blocked),
    do: "The retry could not start. Review the reason and choose a fresh recovery action."

  defp schedule_description(:interrupted),
    do: "Activation was interrupted. Review the attempts and choose a fresh recovery action."

  defp action_explanation(:schedule_retry),
    do:
      "Schedule this exact operation for the displayed time, about one minute from now. The schedule survives restart. Authority, verified retry-safe evidence and limits are checked again when due. A new attempt needs its own budget reservation; original costs and deadline remain in force."

  defp action_explanation(:cancel_retry),
    do:
      "Cancel this pending retry schedule. Cancellation succeeds only before activation and does not stop any previously dispatched operation."

  defp action_explanation(:retry),
    do:
      "Retry this exact operation using the host’s verified retry-safe evidence, then continue eligible remaining steps. The new attempt needs its own budget reservation. Prior costs, attempt limits and the original deadline remain in force. Completed work is preserved."

  defp action_explanation(:resume),
    do:
      "Continue only work that has never been dispatched. Completed outputs and approvals are preserved. The original deadline, budget and attempt limits still apply."

  defp action_explanation(:cancel_effect),
    do:
      "Ask the host to stop this exact external operation. It may already have completed. A lost response leaves the outcome unknown; use Check outcome to inspect it. This run stays as it is."

  defp action_explanation(:reconcile),
    do:
      "Ask the host to inspect this exact attempt. This records evidence without restarting work."

  defp action_explanation(:pause),
    do:
      "Pause this run: no new attempt starts, and a running journaled step stops at its next call without making it. Nothing it recorded is lost; unpause to go on."

  defp action_explanation(:unpause),
    do:
      "Let this run go on. Each stopped step resumes on a new attempt that reuses its recorded calls, and held steps start."

  defp action_explanation(:rewind),
    do:
      "Run this finished run again as a new run, from this step: it and every step after it run again, the others keep their results. Give a corrected input for the step if the original was wrong. The original run is unchanged."

  defp action_explanation(:resolve_step),
    do:
      "Complete this waiting step with an output you give, or skip it, so the steps after it proceed. Use it when what the step waits for will not come; the run records who did it and why."

  defp action_explanation(:score_run),
    do:
      "Say how good this run's result was. Scores are averaged per workflow and worker build, and a build ramp can roll back when its runs score low."

  defp action_explanation(:reschedule_timer),
    do:
      "Move this step's timer: a sleep wakes, a wait times out, at the time you set (now by default) instead of its own. Capped at the run's deadline; the run records who moved it and why."

  defp action_explanation(:answer),
    do:
      "Answer the question this step asked; it goes on with your answer. Loom checks the answer against the question's schema first."

  defp action_explanation(:cancel),
    do: "Stop admitting new work for this run. An active external effect may remain uncertain."

  defp action_explanation(action) when action in [:approve, :reject],
    do: Loom.Dashboard.Approvals.consequence(action)

  defp action_explanation(_),
    do: "This decision applies only to the candidate and evidence you reviewed."

  defp action_label(:schedule_retry), do: "Retry in 1 minute"
  defp action_label(:cancel_retry), do: "Cancel retry schedule"
  defp action_label(:retry), do: "Retry operation"
  defp action_label(:resume), do: "Resume workflow"
  defp action_label(:cancel_effect), do: "Stop external work"
  defp action_label(:reconcile), do: "Check outcome"
  defp action_label(:approve), do: "Approve step"
  defp action_label(:reject), do: "Reject step"
  defp action_label(:cancel), do: "Cancel run"
  defp action_label(:pause), do: "Pause run"
  defp action_label(:unpause), do: "Unpause run"
  defp action_label(:rewind), do: "Rewind from this step"
  defp action_label(:resolve_step), do: "Complete or skip step"
  defp action_label(:score_run), do: "Score run"
  defp action_label(:reschedule_timer), do: "Move timer"
  defp action_label(:answer), do: "Answer question"
  defp action_word(:pause), do: "pause"
  defp action_word(:unpause), do: "unpause"
  defp action_word(:rewind), do: "rewind"
  defp action_word(:resolve_step), do: "resolution"
  defp action_word(:score_run), do: "score"
  defp action_word(:reschedule_timer), do: "timer change"
  defp action_word(:answer), do: "answer"

  defp action_word(:schedule_retry), do: "retry schedule"
  defp action_word(:cancel_retry), do: "schedule cancellation"
  defp action_word(:retry), do: "retry"
  defp action_word(:resume), do: "continuation"
  defp action_word(:cancel_effect), do: "external cancellation"
  defp action_word(:reconcile), do: "outcome check"
  defp action_word(:approve), do: "approval"
  defp action_word(:reject), do: "rejection"
  defp action_word(:cancel), do: "cancellation"

  defp rewind_input(%{step_inputs: [%{input: input}]}), do: Jason.encode!(input)
  defp rewind_input(_), do: ""

  def statuses,
    do: [
      :running,
      :waiting_for_approval,
      :paused,
      :completed,
      :failed,
      :rejected,
      :cancelled,
      :suspended,
      :cancelling,
      :held
    ]

  def label(:waiting_for_approval), do: "Waiting for approval"
  def label(:waiting_gate), do: "Waiting for approval"
  def label(:waiting_dependencies), do: "Waiting for dependencies"
  def label(:retry_waiting), do: "Waiting to retry"
  def label(status), do: status |> to_string() |> String.replace("_", " ") |> String.capitalize()
  def count(rows, statuses), do: Enum.count(rows, &(&1.status in statuses))

  def queue_wait(%{queued_at_unix_ms: queued, started_at_unix_ms: started})
      when is_integer(queued) and is_integer(started) and started >= queued, do: started - queued

  def queue_wait(_), do: nil

  def duration(value) when is_integer(value) and value < 1000, do: "#{value} ms"

  def duration(value) when is_integer(value) and value < 60_000,
    do: "#{Float.round(value / 1000, 1)} s"

  def duration(value) when is_integer(value),
    do: "#{div(value, 60_000)}m #{div(rem(value, 60_000), 1000)}s"

  def duration(_), do: "—"

  def timestamp(ms) when is_integer(ms) do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, datetime} -> Calendar.strftime(datetime, "%b %d, %H:%M:%S UTC")
      {:error, _} -> "#{ms} ms since epoch"
    end
  end

  def timestamp(_), do: "—"

  def iso(ms) when is_integer(ms) do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, datetime} -> DateTime.to_iso8601(datetime)
      {:error, _} -> nil
    end
  end

  def iso(_), do: nil

  # Tokenize the serialized JSON, never HTML. HEEx escapes every token so host
  # output cannot inject markup, while copying still yields the exact JSON text.
  @json_tokens ~r/("(?:\\.|[^"\\])*"\s*:|"(?:\\.|[^"\\])*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?|\b(?:true|false|null)\b)/u

  attr(:value, :any, required: true)

  def json_code(assigns) do
    tokens =
      @json_tokens
      |> Regex.split(json(assigns.value), include_captures: true, trim: true)
      |> Enum.map(fn text ->
        kind =
          cond do
            String.starts_with?(text, "\"") and String.ends_with?(text, ":") -> "key"
            String.starts_with?(text, "\"") -> "string"
            text in ["true", "false"] -> "boolean"
            text == "null" -> "null"
            Regex.match?(~r/^-?\d/, text) -> "number"
            true -> "punctuation"
          end

        %{kind: kind, text: text}
      end)

    assigns = assign(assigns, tokens: tokens, encrypted: encrypted?(assigns.value))

    # Encrypted values are marked, so the browser can ask the host's codec endpoint
    # to decode them in place; Loom itself never sees keys or plaintext.
    ~H"""
    <pre class="loom-json" tabindex="0" aria-label="JSON" data-loom-encrypted={@encrypted}><code><span :for={token <- @tokens} class={"loom-json-#{token.kind}"}>{token.text}</span></code></pre>
    """
  end

  # A call with its own retry policy: how often it failed, its last error and,
  # while it waits out a backoff, when it runs again.
  defp retry_note(entry) do
    error =
      case Map.get(entry, :last_error) do
        %{"type" => type, "message" => message} -> "#{type}: #{String.slice(message, 0, 160)}"
        %{"loom:encrypted" => _} -> "encrypted"
        %{"loom:offloaded" => _} -> "offloaded"
        _ -> "unknown"
      end

    next =
      if entry.status == :open and is_integer(Map.get(entry, :retry_at_unix_ms)),
        do: "; runs again at #{timestamp(entry.retry_at_unix_ms)}",
        else: ""

    "failed #{entry.tries}× (last: #{error})#{next}"
  end

  # A short form of a question: its text, or its JSON cut to a line.
  defp question_text(text) when is_binary(text), do: "“" <> String.slice(text, 0, 160) <> "”"

  defp question_text(value),
    do: value |> :json.encode() |> IO.iodata_to_binary() |> String.slice(0, 160)

  # Values the host's codec endpoint can decode: encrypted envelopes and
  # references to offloaded large payloads.
  @doc false
  def encrypted?(%{"loom:encrypted" => _}), do: true
  def encrypted?(%{"loom:offloaded" => ref}) when is_map(ref), do: true
  def encrypted?(value) when is_map(value), do: Enum.any?(Map.values(value), &encrypted?/1)
  def encrypted?(value) when is_list(value), do: Enum.any?(value, &encrypted?/1)
  def encrypted?(_), do: false

  def json(value),
    do:
      value
      |> :json.encode()
      |> IO.iodata_to_binary()
      |> Jason.decode!()
      |> Jason.encode!(pretty: true)

  def event_name(name),
    do: name |> String.replace("workflow_", "") |> String.replace("_", " ") |> String.capitalize()

  def event_description(%{type: "repair_blocked"}), do: "Repair blocked by its evidence or limits"

  def event_description(%{type: "repair_satisfied"}),
    do: "Repair skipped after verified satisfaction"

  def event_description(%{type: "workflow_retry_scheduled"}), do: "Retry scheduled"

  def event_description(%{type: "step_skipped"}), do: "Step skipped by its run_if condition"

  def event_description(%{type: "operation_retry_scheduled"}),
    do: "Automatic retry scheduled after a failure"

  def event_description(%{type: "workflow_retry_schedule_cancelled"}),
    do: "Retry schedule cancelled"

  def event_description(%{type: "workflow_retry_schedule_blocked"}), do: "Retry schedule blocked"

  def event_description(%{type: "workflow_retry_requested"}),
    do: "Retry authorized for the reviewed attempt"

  def event_description(%{type: "workflow_resume_requested"}),
    do: "Workflow continuation requested"

  def event_description(%{type: "workflow_resumed"}),
    do: "Workflow resumed with completed work preserved"

  def event_description(%{data: %{"actor_id" => actor, "decision" => decision}}),
    do: "#{actor}: #{decision}"

  def event_description(%{data: %{"actor_id" => actor, "reason" => reason}}),
    do: "#{actor}: #{reason}"

  def event_description(%{data: %{"status" => status}}), do: label(status)

  def event_description(%{type: "operation_cancellation_requested"}),
    do: "External cancellation requested for the selected attempt."

  def event_description(%{type: "operation_budget_denied"}),
    do: "Operation admission denied by its budget"

  def event_description(%{type: "operation_usage_checked"}),
    do: "Usage evidence checked without rerunning work"

  def event_description(%{type: "operation_rate_limited", data: %{"limiters" => limiters}})
      when is_list(limiters),
      do: "Waiting for shared rate limits to refill: #{Enum.join(limiters, ", ")}"

  def event_description(%{type: "operation_waiting_for_capacity"}),
    do: "Waiting until fewer operations are outstanding"

  def event_description(%{type: "operation_circuit_open", data: %{"circuit_breakers" => names}})
      when is_list(names),
      do: "Waiting for an open circuit breaker: #{Enum.join(names, ", ")}"

  def event_description(%{type: "step_cache_hit", data: %{"cached_from" => from}}),
    do: "Completed from the cross-run cache (recorded by #{from})"

  def event_description(%{type: "operation_capacity_denied"}),
    do: "Operation admission denied: outstanding capacity limit reached"

  def event_description(%{type: "operation_reconciliation_requested"}),
    do: "Host outcome check requested"

  def event_description(%{type: "operation_reconciled", data: %{"outcome" => outcome}}),
    do: "Host observed: #{label(outcome)}"

  def event_description(%{type: "operation_reconciled", data: %{"error" => error}}),
    do: "Outcome check: #{label(error)}"

  def event_description(%{data: %{"decision" => decision}}), do: "Host decision: #{decision}"
  def event_description(%{data: %{"reason" => reason}}), do: label(reason)
  def event_description(_), do: "Workflow accepted by Loom"

  def run_reason(status, event \\ nil)

  def run_reason(:waiting_for_approval, _),
    do:
      "Execution has reached a host approval gate. Open Decisions to inspect the candidate and evidence."

  def run_reason(:suspended, _),
    do:
      "Execution is paused for recovery. Open Execution to review the outcome evidence. Confirming an outcome does not resume work."

  def run_reason(:failed, %{type: "workflow_stopping", data: %{"reason" => reason}})
      when is_binary(reason) and reason != "",
      do: "Recorded stop reason: " <> reason

  def run_reason(:failed, _),
    do:
      "The cause of this run’s failure is unavailable in the retained summary evidence. Inspect recorded history and attempt evidence."

  defp repair_status(%{status: :blocked, reason: reason}),
    do: Loom.Dashboard.Actions.error(reason)

  defp repair_status(%{status: :satisfied}),
    do:
      "The host verified that no further repair was needed. The evidence step’s output was carried forward."

  defp repair_status(%{status: :admitted}),
    do:
      "The repair passed its progress checks. This admission remains counted across retries and restarts."

  defp repair_status(_), do: "Waiting for verified progress evidence from the host."

  def journal_duration(%{began_at_unix_ms: began, finished_at_unix_ms: finished})
      when is_integer(began) and is_integer(finished),
      do: duration(finished - began)

  def journal_duration(_), do: "—"

  def step_reason(%{repair: %{status: :blocked, reason: reason}}),
    do: Loom.Dashboard.Actions.error(reason)

  def step_reason(%{status: :waiting_gate}), do: "This step needs an approval from its host."
  def step_reason(%{status: :waiting_dependencies}), do: "Waiting for upstream steps to complete."

  def step_reason(%{status: :sleeping}),
    do: "This step is sleeping until its recorded wake time. No worker or capacity is held."

  def step_reason(%{status: :skipped}),
    do: "Its run_if condition was not met, so it ran no work. Later steps treat it as settled."

  def step_reason(%{status: :retry_waiting}),
    do: "The last attempt failed. Its retry policy starts a new attempt after the backoff delay."

  def step_reason(%{status: :uncertain}),
    do: "This step did not confirm completion. Review the latest recovery evidence."

  def step_reason(%{status: :running}), do: "The registered operation is executing."
  def step_reason(%{status: :completed}), do: "This step completed successfully."
  def step_reason(%{status: status}), do: "Step is #{String.downcase(label(status))}."

  def error_text(:forbidden),
    do: "Your host has not authorized this view, or your access has expired."

  def error_text(:query_limit_exceeded),
    do:
      "This creation range contains too many runs to query at once. Choose a narrower time range; totals are unavailable."

  def error_text(:invalid_cursor),
    do: "This page cursor does not match the selected filters. Return to the first page."

  def error_text(:invalid_time_range),
    do: "Choose a valid UTC creation range with the start before the end."

  def error_text(:not_found), do: "This run is not available in your current scope."

  def error_text(_),
    do: "The engine is temporarily unavailable. This page will try again automatically."
end
