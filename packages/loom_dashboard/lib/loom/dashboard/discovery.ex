# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Discovery do
  @moduledoc false
  use Phoenix.Component
  import Loom.Dashboard.Components
  alias Loom.Dashboard.Live

  def path(base, action, params) when action in [:events, :scheduled],
    do:
      Live.path(
        String.trim_trailing(base, "/") <> "/" <> to_string(action),
        Map.take(params, ~w(workspace discovery_cursor discovery_q discovery_type))
      )

  def load(socket, access) do
    params = socket.assigns.params
    call = if socket.assigns.live_action == :events, do: :event_feed, else: :scheduled_runs

    result =
      apply(Loom, call, [
        access.instance,
        access.context,
        [
          cursor: params["discovery_cursor"],
          search: params["discovery_q"],
          type: params["discovery_type"],
          limit: 20
        ]
      ])

    state =
      case result do
        {:ok, page} -> %{page: page, error: nil}
        {:error, error} -> %{page: nil, error: error.code}
      end

    assign(socket,
      discovery: state,
      error: nil,
      run: nil,
      page_title: "Loom · #{title(socket.assigns.live_action)}"
    )
  end

  def title(:events), do: "Events"
  def title(:scheduled), do: "Scheduled runs"

  attr(:state, :map, required: true)
  attr(:action, :atom, required: true)
  attr(:params, :map, required: true)
  attr(:base, :string, required: true)

  def page(assigns) do
    ~H"""
    <div id={"#{@action}-page"}>
      <div class="loom-heading">
        <div>
          <h1>{title(@action)}</h1>
          <p>
            {if @action == :events,
              do: "Retained workflow events across your authorized runs.",
              else: "Exact delayed retries, their due times and durable outcomes."}
          </p>
        </div><.link
          navigate={path(@base, @action, Map.delete(@params, "discovery_cursor"))}
          class="loom-button"
        >Refresh</.link>
      </div>
      <div class="loom-panel">
        <form
          phx-change="discovery_filter"
          phx-submit="discovery_filter"
          class="loom-filters"
          id="discovery-filters"
        >
          <label class="loom-search"><.icon name="search" /><span class="loom-sr-only">Search {title(
            @action
          )}</span>
          <input
            name="filters[q]"
            value={@params["discovery_q"]}
            placeholder="Search runs or event types…"
            phx-debounce="250"
          /></label>
          <label class="loom-select">
            {if @action == :events, do: "Event type", else: "State"}
            <input
              :if={@action == :events}
              name="filters[type]"
              value={@params["discovery_type"]}
              placeholder="All types"
              phx-debounce="250"
            />
            <select :if={@action == :scheduled} name="filters[type]">
              <option
                :for={
                  status <- [
                    "",
                    "scheduled",
                    "started",
                    "completed",
                    "blocked",
                    "cancelled",
                    "interrupted"
                  ]
                }
                value={status}
                selected={status == @params["discovery_type"]}
              >
                {if status == "", do: "All states", else: String.capitalize(status)}
              </option>
            </select>
          </label>
        </form>
        <div :if={@state.error} class="loom-empty" role="status">
          <h2>
            {if @state.error == :stale_cursor,
              do: "The visible evidence changed",
              else: "Data unavailable"}
          </h2>
          <p>
            {if @state.error == :query_limit_exceeded,
              do: "The authorized discovery exceeds its scan limit. No partial totals are shown.",
              else: "Refresh to load the current authorized records."}
          </p>
          <.link
            navigate={
              path(@base, @action, Map.take(@params, ~w(workspace discovery_q discovery_type)))
            }
            class="loom-button"
          >Refresh results</.link>
        </div>
        <div
          :if={@state.page}
          class="loom-table-scroll"
          tabindex="0"
          role="region"
          aria-label={title(@action)}
        >
          <table class="loom-table" id="discovery-table">
            <thead>
              <tr>
                <th>{if @action == :events, do: "Timestamp · UTC", else: "Not before · UTC"}</th><th>
                  {if @action == :events, do: "Event", else: "State"}
                </th><th>Workflow / run</th><th>
                  {if @action == :events, do: "Actor", else: "Exact attempt"}
                </th><th>Inspect</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @state.page.entries} data-workflow={row.workflow_id}>
                <td>
                  {timestamp(if @action == :events, do: row.at_unix_ms, else: row.not_before_unix_ms)}
                </td>
                <td>
                  <span
                    class={
                      if @action == :events,
                        do: "loom-badge loom-event-type event-#{row.type}",
                        else: "loom-badge status-#{row.status}"
                    }
                    title={if @action == :events, do: row.type}
                  >{if @action == :events,
                    do: label(row.type),
                    else: label(row.status)}</span>
                </td>
                <td>
                  <.link class="loom-run-name" navigate={entry_path(@base, @action, @params, row)}><div>
                    <strong>{row.name}</strong><small>{row.workflow_id}</small>
                  </div></.link>
                </td>
                <td>
                  {if @action == :events,
                    do: if(row.actor_id == :null, do: "Not recorded", else: row.actor_id),
                    else: row.step_id <> " / " <> row.attempt_id}
                </td>
                <td>
                  <.link navigate={entry_path(@base, @action, @params, row)} class="loom-text-link">Inspect →</.link>
                </td>
              </tr>
            </tbody>
          </table>
          <div :if={@state.page.entries == []} class="loom-empty">
            <h2>No matching records</h2><p>New matching evidence appears on refresh.</p>
          </div>
        </div>
        <div :if={@state.page} class="loom-pagination">
          <span>{@state.page.total} retained records · Observed {timestamp(@state.page.as_of_unix_ms)} UTC</span>
          <.link
            :if={@state.page.has_more}
            navigate={
              path(@base, @action, Map.put(@params, "discovery_cursor", @state.page.next_cursor))
            }
            class="loom-button"
          >Next →</.link>
        </div>
      </div>
      <p :if={@action == :events} class="loom-note">
        Events are retained audit evidence, separate from captured logs. Expired history may be unavailable.
      </p>
      <p :if={@state.page && @state.page.expired_workflows > 0} class="loom-note">
        {@state.page.expired_workflows} visible runs have an expired event window.
      </p>
      <div :if={@action == :scheduled} class="loom-support-grid">
        <section class="loom-panel loom-support-card">
          <h2>Before dispatch</h2><ol>
            <li>
              <strong>Keep the target exact</strong><p>
                Run, step and attempt remain bound to the retry.
              </p>
            </li><li>
              <strong>Recheck authority and evidence</strong><p>
                Eligibility can change before the due time.
              </p>
            </li><li>
              <strong>Apply limits and budgets</strong><p>
                A scheduled time is not a promise of admission.
              </p>
            </li>
          </ol>
        </section>
        <section class="loom-panel loom-support-card">
          <h2>One-time work, recurring work</h2><p>
            Scheduled runs coordinate exact delayed retries. Cron jobs create recurring workflow submissions with their own cadence.
          </p><.link
            navigate={Loom.Dashboard.Schedules.path(@base, Map.take(@params, ["workspace"]))}
            class="loom-button"
          >Open cron jobs →</.link>
        </section>
      </div>
      <p :if={@action == :scheduled} class="loom-note">
        The engine rechecks current authority, retry evidence, deadlines and admission when due. A due time is not a guarantee of execution.
      </p>
    </div>
    """
  end

  defp entry_path(base, :events, params, row),
    do:
      Live.run_path(
        base,
        row.workflow_id,
        Map.merge(Map.take(params, ~w(workspace)), %{
          "tab" => "execution",
          "history" => "1",
          "event_after" => max(row.sequence - 1, 0)
        })
      ) <> "#event-#{row.sequence}"

  defp entry_path(base, :scheduled, params, row),
    do:
      Live.run_path(
        base,
        row.workflow_id,
        Map.merge(Map.take(params, ~w(workspace)), %{
          "tab" => "execution",
          "step" => row.step_id,
          "attempt" => row.attempt_id
        })
      )
end
