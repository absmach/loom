# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Sessions do
  @moduledoc false
  use Phoenix.Component
  alias Loom.Dashboard.{Components, Live}

  @keys ~w(workspace session_namespace session_id session_cursor sessions_cursor)
  def path(base, params),
    do: Live.path(String.trim_trailing(base, "/") <> "/sessions", Map.take(params, @keys))

  def index_path(base, params), do: path(base, Map.take(params, ~w(workspace sessions_cursor)))

  def detail_path(base, params, session) do
    path(
      base,
      Map.merge(Map.take(params, ~w(workspace sessions_cursor)), %{
        "session_namespace" => session.namespace,
        "session_id" => session.id
      })
    )
  end

  def run_path(base, params, run) do
    Live.run_path(base, run.workflow_id, Map.put(Map.take(params, @keys), "return_session", "1"))
  end

  def selected?(params),
    do: params["session_namespace"] not in [nil, ""] or params["session_id"] not in [nil, ""]

  def load(socket, access) do
    params = socket.assigns.params
    config = socket.assigns.collection_options
    cursor_key = if selected?(params), do: "session_cursor", else: "sessions_cursor"

    query = [
      limit: config.page_size,
      cursor: params[cursor_key] || "",
      scan_limit: min(Keyword.get(config.limits, :scan_limit, 10_000), 10_000)
    ]

    query =
      if selected?(params),
        do:
          Keyword.put(query, :session, %{
            namespace: params["session_namespace"],
            id: params["session_id"]
          }),
        else: query

    state =
      case Loom.sessions(access.instance, access.context, query) do
        {:ok, page} -> %{data: page, error: nil}
        {:error, error} -> %{data: nil, error: error.code}
      end

    assign(socket, sessions: state, run: nil, error: nil, page_title: "Loom · Sessions")
  end

  defp message(:stale_cursor),
    do: "The session evidence or readable runs changed. Refresh to start from the first page."

  defp message(:query_limit_exceeded),
    do:
      "This workspace exceeds the session discovery limit. Sessions and counts are unavailable; your host can review the query scope."

  defp message(:not_found), do: "This session has no currently readable runs."

  defp message(:invalid_input),
    do: "This session link is invalid. Return to Sessions to choose a session."

  defp message(_),
    do: "Session data is unavailable. Access and evidence are checked again on each refresh."

  attr(:session, :any, required: true)
  attr(:base, :string, required: true)
  attr(:params, :map, required: true)

  def membership(assigns) do
    ~H"""
    <p :if={is_map(@session)} id="run-session" class="loom-session-membership">
      Session
      <.link navigate={detail_path(@base, @params, @session)}>{@session.namespace} / {@session.id}</.link>
    </p>
    """
  end

  attr(:page, :map, required: true)
  attr(:base, :string, required: true)
  attr(:params, :map, required: true)

  def page(assigns) do
    assigns =
      assign(assigns,
        detail: selected?(assigns.params),
        cursor_key: if(selected?(assigns.params), do: "session_cursor", else: "sessions_cursor")
      )

    ~H"""
    <div id="sessions-page">
      <.link :if={@detail} navigate={index_path(@base, @params)} class="loom-back">← Back to sessions</.link>
      <div class="loom-heading">
        <div>
          <p :if={@detail} class="loom-eyebrow">SESSION</p>
          <h1>{if @detail, do: @params["session_id"], else: "Sessions"}</h1>
          <p :if={@detail} class="loom-muted">{@params["session_namespace"]}</p>
        </div>
        <.link
          id="sessions-refresh"
          class="loom-button"
          patch={path(@base, Map.delete(@params, @cursor_key))}
        >Refresh</.link>
      </div>
      <p class="loom-muted">
        Related runs from host-declared conversations and requests, across all run dates. Run states and approvals remain independent.
      </p>
      <div :if={@page.error} id="sessions-error" role="alert" class="loom-callout">
        {message(@page.error)}
      </div>
      <div :if={@page.data}>
        <p id="session-coverage" class="loom-muted">
          {@page.data.total_runs} readable runs{if !@detail,
            do: " in #{@page.data.total_sessions} sessions"} · Observed {Components.timestamp(
            @page.data.as_of_unix_ms
          )}.
          Counts reflect current access.
        </p>
        <section :if={@detail} class="loom-panel loom-session-summary" id="session-summary">
          <h2>Session context</h2>
          <dl>
            <dt>Session</dt><dd class="loom-mono">{@params["session_id"]}</dd>
            <dt>Namespace</dt><dd>{@params["session_namespace"]}</dd>
            <dt>Related runs</dt><dd>{@page.data.total_runs} currently readable</dd>
          </dl>
          <p id="session-freshness" class="loom-muted">
            Last recorded run update: {Components.timestamp(@page.data.session.updated_at_unix_ms)}. External conversation activity is not tracked here.
          </p>
          <div class="loom-session-statuses" aria-label="Readable run states">
            <span :for={{status, count} <- Enum.sort(@page.data.session.counts)}><Components.badge status={
              status
            } /> {count}</span>
          </div>
        </section>
        <p :if={!@detail && @page.data.sessions == []} id="sessions-empty">
          No sessions are recorded for your readable runs. Your host can attach a session identity when submitting a run.
        </p>
        <div
          :if={@detail || @page.data.sessions != []}
          class="loom-panel loom-table-scroll"
          tabindex="0"
          role="region"
          aria-label={if @detail, do: "Session runs", else: "Sessions"}
        >
          <table :if={!@detail} id="sessions-table" class="loom-table">
            <thead>
              <tr>
                <th>Session</th><th>Namespace</th><th>Readable runs</th><th>Last run update</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={session <- @page.data.sessions}>
                <td><.link navigate={detail_path(@base, @params, session)}>{session.id}</.link></td>
                <td>{session.namespace}</td><td>{session.run_count}</td><td>
                  {Components.timestamp(session.updated_at_unix_ms)}
                </td>
              </tr>
            </tbody>
          </table>
          <table :if={@detail} id="session-runs-table" class="loom-table">
            <thead>
              <tr>
                <th>Run</th><th>Status</th><th>Created</th><th>Last run update</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={run <- @page.data.workflows}>
                <td>
                  <.link navigate={run_path(@base, @params, run)}>{run.name}</.link><small class="loom-muted">{run.host_run_id}</small>
                </td>
                <td><Components.badge status={run.status} /></td><td>
                  {Components.timestamp(run.created_at_unix_ms)}
                </td><td>{Components.timestamp(run.updated_at_unix_ms)}</td>
              </tr>
            </tbody>
          </table>
        </div>
        <nav class="loom-pagination" aria-label="Session pages">
          <.link
            :if={@page.data.offset > 0}
            class="loom-button"
            patch={path(@base, Map.delete(@params, @cursor_key))}
          >First page</.link>
          <.link
            :if={@page.data.has_more}
            class="loom-button"
            patch={path(@base, Map.put(@params, @cursor_key, @page.data.next_cursor))}
          >Next →</.link>
        </nav>
      </div>
    </div>
    """
  end
end
