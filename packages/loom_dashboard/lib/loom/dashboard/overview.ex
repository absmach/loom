# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Overview do
  @moduledoc false
  use Phoenix.Component
  import Loom.Dashboard.Components
  alias Loom.Dashboard.{Attention, Live, Resources, RunNavigation}

  def health(access) do
    %{
      workers: value(Loom.executors(access.instance, access.context)),
      resources: value(Loom.resources(access.instance, access.context))
    }
  end

  defp value({:ok, value}), do: value
  defp value(_), do: nil

  def path(base, params),
    do: Live.path(String.trim_trailing(base, "/") <> "/overview", Map.take(params, ~w(workspace)))

  attr(:health, :map, default: nil)
  attr(:runs, :list, required: true)
  attr(:aggregate, :map, default: nil)
  attr(:cohort_error, :atom, default: nil)
  attr(:history, :map, default: nil)
  attr(:history_error, :atom, default: nil)
  attr(:attention, :map, default: nil)
  attr(:attention_error, :any, default: nil)
  attr(:params, :map, required: true)
  attr(:base, :string, required: true)

  def page(assigns) do
    assigns = assign(assigns, :collection, Map.put(assigns.params, "view", "all"))

    assigns =
      assign(
        assigns,
        :terminal,
        if(assigns.aggregate,
          do:
            Enum.sum(
              for s <- [:completed, :failed, :rejected, :cancelled],
                  do: assigns.aggregate.by_status[s]
            ),
          else: 0
        )
      )

    ~H"""
    <div id="overview-page">
      <div class="loom-heading">
        <div>
          <p class="loom-eyebrow">Workspace overview</p>
          <h1>Everything in motion.</h1>
          <p>Your workflows, decisions and execution in one place.</p>
        </div>
        <.link navigate={path(@base, @params)} class="loom-button">Latest 24 hours</.link>
      </div>
      <section class="loom-overview-attention" aria-label="Attention summary">
        <.icon name="attention" />
        <div>
          <strong :if={@attention}>{@attention.total_issues} unresolved issues</strong>
          <strong :if={!@attention}>Attention summary unavailable</strong>
          <p :if={@attention}>Approvals, recovery and blocked work across all run dates.</p>
          <p :if={!@attention}>The inbox could not be loaded. Run metrics are shown separately.</p>
        </div>
        <.link
          id="overview-inbox"
          navigate={Attention.path(@base, @params |> Map.take(~w(workspace)))}
          class="loom-button loom-button-primary"
        >Open inbox →</.link>
      </section>
      <p class="loom-overview-range loom-muted">
        Runs created from {@params["from"]} to {@params["to"]} UTC (exclusive).
      </p>
      <div :if={@cohort_error} class="loom-callout" role="status">
        <p>Run totals are unavailable. Open Runs to adjust the range or filters.</p>
        <.link navigate={Live.path(@base, @collection)} class="loom-button">Open runs</.link>
      </div>
      <div :if={@aggregate} class="loom-stats" id="overview-stats">
        <div class="loom-stat">
          <span>Runs created</span><strong>{@aggregate.total}</strong><small>All pages in the creation range</small>
        </div>
        <div class="loom-stat">
          <span>Terminal success</span><strong class="loom-success">{if @terminal > 0,
            do: "#{Float.round(@aggregate.by_status.completed * 100 / @terminal, 2)}%",
            else: "—"}</strong><small>{@aggregate.by_status.completed} of {@terminal} terminal runs</small>
        </div>
        <div class="loom-stat">
          <span>p95 time to finish</span><strong>{duration(
            if @history, do: @history.summary.duration.p95_ms
          )}</strong><small>Runs finished in this UTC range</small>
        </div>
        <div class="loom-stat">
          <span>Verified usage · microunits</span><strong>{usage(
            @aggregate,
            :verified_usage_microunits
          )}</strong><small>{usage(@aggregate, :reserved_microunits)} still reserved · host denomination</small>
        </div>
      </div>
      <div class="loom-overview-grid">
        <.throughput history={@history} error={@history_error} />
        <section class="loom-panel loom-overview-health">
          <div class="loom-panel-title">
            <h2>Execution health</h2><.link
              class="loom-button"
              navigate={Resources.execution_path(@base, Map.take(@params, ~w(workspace)))}
            >Inspect</.link>
          </div>
          <.link
            :for={{tab, icon, title, detail} <- health_rows(@health, @aggregate)}
            navigate={
              Resources.execution_path(
                @base,
                Map.put(Map.take(@params, ~w(workspace)), "resource_tab", tab)
              )
            }
            class="loom-health-row"
          >
            <span class="loom-health-icon"><.icon name={icon} /></span><div>
              <strong>{title}</strong><small>{detail}</small>
            </div><span>→</span>
          </.link>
          <p class="loom-note">
            Current host observations. Missing or stale evidence remains explicit.
          </p>
        </section>
      </div>
      <section class="loom-panel" id="overview-recent">
        <div class="loom-panel-title">
          <h2>Recent runs</h2><.link navigate={Live.path(@base, @collection)} class="loom-text-link">View all runs →</.link>
        </div>
        <div class="loom-table-scroll" tabindex="0" role="region" aria-label="Recent runs">
          <table class="loom-table">
            <thead>
              <tr>
                <th>Workflow / run</th><th>Status</th><th>Version</th><th>Elapsed</th><th>
                  Created · UTC
                </th><th>Inspect</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={run <- Enum.take(@runs, 5)}>
                <td>
                  <.link
                    navigate={
                      Live.run_path(@base, run.workflow_id, RunNavigation.from_list(@collection))
                    }
                    class="loom-run-name"
                  ><div><strong>{run.name}</strong><small>{run.workflow_id}</small></div></.link>
                </td>
                <td><.badge status={run.status} /></td><td>{run.definition_version}</td><td>
                  {duration(run.duration_ms)}
                </td><td>{timestamp(run.created_at_unix_ms)}</td>
                <td>
                  <.link
                    navigate={
                      Live.run_path(@base, run.workflow_id, RunNavigation.from_list(@collection))
                    }
                    aria-label={"Inspect #{run.name}"}
                  >→</.link>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        <div :if={@runs == []} class="loom-empty">
          <h3>{if @cohort_error, do: "Recent runs unavailable", else: "No runs in this range"}</h3><p>
            Open Runs to explore another time range.
          </p>
        </div>
        <div :if={@aggregate} class="loom-pagination">
          <span>Observed {timestamp(@aggregate.as_of_unix_ms)} UTC · latest five in this range</span>
        </div>
      </section>
      <details
        id="overview-attention-details"
        class="loom-panel loom-overview-queue loom-evidence-disclosure"
        phx-mounted={Phoenix.LiveView.JS.ignore_attributes("open")}
      >
        <summary>Needs attention · inspect oldest issues</summary>
        <div class="loom-panel-title">
          <h2>Needs attention</h2><span>Oldest issues first</span>
        </div>
        <div :if={@attention && @attention.issues == []} class="loom-empty">
          <.icon name="gate" /><h3>All caught up</h3><p>No unresolved issues in this workspace.</p>
        </div>
        <p :if={!@attention} class="loom-resource-body loom-muted" role="status">
          Attention data is unavailable.
        </p>
        <.link
          :for={issue <- Enum.take((@attention && @attention.issues) || [], 3)}
          navigate={Attention.issue_path(@base, Map.take(@params, ~w(workspace)), issue)}
          class="loom-overview-issue"
        >
          <span class={"loom-attention-kind kind-#{issue.kind}"}>{Attention.label(issue.kind)}</span>
          <strong>{issue.name}</strong>
          <small>{Attention.age(issue.since_unix_ms, @attention.as_of_unix_ms)} waiting · {Attention.action(
            issue.kind
          )} →</small>
        </.link>
        <div :if={@attention} class="loom-pagination">
          <span>Observed {timestamp(@attention.as_of_unix_ms)} UTC</span>
        </div>
      </details>
    </div>
    """
  end

  defp usage(%{usage: %{status: :available} = usage}, key), do: metric(usage[key])
  defp usage(_, _), do: "—"
  defp metric(value) when is_number(value), do: value
  defp metric(_), do: "—"

  defp health_rows(health, aggregate) do
    workers =
      case health && health.workers do
        %{status: :available, executors: workers, freshness: freshness} ->
          "#{length(workers)} reported · #{freshness}"

        _ ->
          "No current inventory available"
      end

    sandboxes =
      case health && health.resources do
        %{status: :available, sandboxes: sandboxes} ->
          "#{length(sandboxes)} host-reported environments"

        _ ->
          "No current inventory available"
      end

    capacity =
      case aggregate do
        %{execution: %{status: :available, local: local}} ->
          "#{metric(local.active)} active · #{metric(local.queued)} queued local workers"

        _ ->
          "Capacity observations unavailable"
      end

    [
      {"workers", "execution", "Workers", workers},
      {"sandboxes", "sandbox", "Sandboxes", sandboxes},
      {"capacity", "limits", "Capacity and limits", capacity}
    ]
  end

  attr(:history, :map, default: nil)
  attr(:error, :atom, default: nil)

  def throughput(assigns) do
    assigns = assign(assigns, :lines, lines(assigns.history))

    ~H"""
    <section class="loom-panel loom-overview-throughput" aria-label="Workflow throughput">
      <div class="loom-panel-title">
        <h2>Workflow throughput</h2><span class="loom-throughput-legend"><span><i class="loom-chart-key status-completed"></i>Completed</span><span><i class="loom-chart-key status-failed"></i>Failed</span></span>
      </div>
      <p :if={!@history} class="loom-note" role="status">
        Finish-time history is unavailable. Open Runs to adjust the range.
      </p>
      <svg
        :if={@history}
        viewBox="0 0 720 230"
        role="img"
        aria-label="Completed and failed runs per time bucket"
      >
        <defs>
          <linearGradient id="overview-fill" x1="0" y1="0" x2="0" y2="1">
            <stop offset="0%" stop-color="currentColor" stop-opacity=".25" /><stop
              offset="100%"
              stop-color="currentColor"
              stop-opacity="0"
            />
          </linearGradient>
        </defs>
        <g :for={n <- 0..3}>
          <line x1="45" x2="700" y1={20 + n * 55} y2={20 + n * 55} class="loom-chart-grid" /><text
            x="8"
            y={24 + n * 55}
          >
            {round(@lines.peak * (3 - n) / 3)}
          </text>
        </g>
        <path d={"M 45 185 L " <> @lines.completed <> " L 700 185 Z"} fill="url(#overview-fill)" />
        <polyline
          points={@lines.completed}
          fill="none"
          stroke="var(--loom-green)"
          stroke-width="2.5"
        />
        <polyline points={@lines.failed} fill="none" stroke="var(--loom-red)" stroke-width="2" />
        <text x="45" y="220">{String.slice(iso(@history.from_unix_ms), 11, 5)} UTC</text><text
          x="645"
          y="220"
        >
          {String.slice(iso(@history.before_unix_ms), 11, 5)} UTC
        </text>
      </svg>
      <p :if={@history} class="loom-note">
        {@history.summary.total} finishes · finish time across matching runs
      </p>
    </section>
    """
  end

  defp lines(nil), do: %{peak: 1, completed: "", failed: ""}

  defp lines(history) do
    buckets = history.buckets

    peak =
      Enum.reduce(buckets, 1, fn b, acc ->
        max(acc, max(b.by_status.completed, b.by_status.failed))
      end)

    points = fn status ->
      buckets
      |> Enum.with_index()
      |> Enum.map_join(" ", fn {b, i} ->
        "#{45 + i * 655 / max(1, length(buckets) - 1)},#{185 - b.by_status[status] * 165 / peak}"
      end)
    end

    %{peak: peak, completed: points.(:completed), failed: points.(:failed)}
  end
end
