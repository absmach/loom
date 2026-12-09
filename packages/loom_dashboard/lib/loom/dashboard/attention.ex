# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Attention do
  @moduledoc false
  use Phoenix.Component
  alias Loom.Dashboard.{Components, Live}

  @kinds [
    {"all", :all, "All issues"},
    {"approval_needed", :approval_needed, "Approvals"},
    {"outcome_unknown", :outcome_unknown, "Unknown outcomes"},
    {"recovery_required", :recovery_required, "Recovery"},
    {"cleanup_unconfirmed", :cleanup_unconfirmed, "Cleanup"},
    {"capacity_blocked", :capacity_blocked, "Capacity"},
    {"budget_blocked", :budget_blocked, "Budget"}
  ]

  def path(base, params),
    do:
      Live.path(
        String.trim_trailing(base, "/") <> "/attention",
        Map.take(params, ~w(workspace issue_kind attention_cursor))
      )

  def kind(value),
    do: Enum.find_value(@kinds, :all, fn {id, atom, _} -> if value == id, do: atom end)

  def load(socket, access) do
    config = socket.assigns.collection_options

    limits =
      for {key, value} <- config.limits,
          key in [:scan_limit, :attempt_scan_limit],
          do: {key, min(value, 10_000)}

    result =
      Loom.attention(
        access.instance,
        access.context,
        [
          kind: kind(socket.assigns.params["issue_kind"]),
          cursor: socket.assigns.params["attention_cursor"],
          limit: config.page_size
        ] ++ limits
      )

    case result do
      {:ok, page} ->
        assign(socket,
          attention: page,
          error: nil,
          run: nil,
          page_title: "Loom · Needs attention"
        )

      {:error, error} ->
        assign(socket, attention: nil, run: nil, error: error.code)
    end
  end

  def issue_path(base, params, issue) do
    Live.run_path(
      base,
      issue.workflow_id,
      Map.merge(Map.take(params, ~w(workspace issue_kind attention_cursor)), %{
        "return_inbox" => "1",
        "tab" => if(issue.kind == :approval_needed, do: "decisions", else: "execution"),
        "step" => known(issue.step_id),
        "attempt" => known(issue.attempt_id)
      })
    )
  end

  defp known(:null), do: nil
  defp known(value), do: value
  def label(:approval_needed), do: "Approval needed"
  def label(:outcome_unknown), do: "Outcome unknown"
  def label(:recovery_required), do: "Recovery required"
  def label(:cleanup_unconfirmed), do: "Cleanup unconfirmed"
  def label(:capacity_blocked), do: "Capacity hold"
  def label(:budget_blocked), do: "Budget hold"
  def action(:capacity_blocked), do: "Review capacity"
  def action(:budget_blocked), do: "Review budget"
  def action(:approval_needed), do: "Review approval"
  def action(:outcome_unknown), do: "Inspect outcome"
  def action(:recovery_required), do: "Review recovery"
  def action(:cleanup_unconfirmed), do: "Inspect cleanup"

  defp explanation(:approval_needed),
    do: "A candidate is ready for review. Inspect its evidence before recording a decision."

  defp explanation(:outcome_unknown),
    do:
      "The operation's outcome is uncertain. Inspect the host evidence before attempting recovery."

  defp explanation(:recovery_required),
    do: "Execution needs an explicit recovery decision based on the recorded attempt."

  defp explanation(:cleanup_unconfirmed),
    do: "Cleanup has not been confirmed. Check the resource and its retained evidence."

  defp explanation(:capacity_blocked),
    do: "Admission is waiting for capacity. Review the limit and the held operation."

  defp explanation(:budget_blocked),
    do: "Admission is waiting for budget. Inspect the reservation and current limits."

  def age(since, now) when is_integer(since) and since <= now do
    seconds = div(now - since, 1000)

    cond do
      seconds < 60 -> "#{seconds}s"
      seconds < 3600 -> "#{div(seconds, 60)}m"
      seconds < 86_400 -> "#{div(seconds, 3600)}h"
      true -> "#{div(seconds, 86_400)}d"
    end
  end

  def age(_, _), do: "Not recorded"

  attr(:page, :map, required: true)
  attr(:params, :map, required: true)
  attr(:base, :string, required: true)

  def page(assigns) do
    assigns =
      assign(assigns,
        kinds: @kinds,
        selected_kind: kind(assigns.params["issue_kind"]),
        featured: assigns.page.issues |> Enum.uniq_by(& &1.kind) |> Enum.take(3)
      )

    ~H"""
    <div id="attention-inbox">
      <div class="loom-heading">
        <div>
          <h1>Needs attention<span class="loom-count">{@page.total_issues}</span></h1>
          <p class="loom-muted">Unresolved issues across all run dates.</p>
        </div>
        <.link
          patch={path(@base, Map.take(@params, ~w(workspace issue_kind)))}
          class="loom-button"
          id="attention-refresh"
        >Refresh inbox</.link>
      </div>
      <div class="loom-stats" id="attention-summary" aria-label="Unresolved issue counts">
        <div
          :for={
            {type, title} <- [
              {:approval_needed, "Awaiting approval"},
              {:outcome_unknown, "Unknown outcomes"},
              {:recovery_required, "Recovery required"},
              {:capacity_blocked, "Capacity holds"}
            ]
          }
          class="loom-stat"
        >
          <span>{title}</span><strong class={"kind-#{type}"}>{Map.get(@page.counts, type, 0)}</strong>
          <small>Across all run dates</small>
        </div>
      </div>
      <nav class="loom-attention-filters" aria-label="Issue types">
        <.link
          :for={{id, type, title} <- @kinds}
          patch={path(@base, Map.put(Map.take(@params, ["workspace"]), "issue_kind", id))}
          class={["loom-button", @selected_kind == type && "is-active"]}
          aria-current={if @selected_kind == type, do: "page"}
        >
          {title}<span>{if type == :all, do: @page.total_issues, else: @page.counts[type]}</span>
        </.link>
      </nav>
      <div :if={@featured != []} class="loom-decision-grid" id="attention-featured">
        <article :for={issue <- @featured} class="loom-panel loom-decision-card">
          <span class={"loom-attention-kind kind-#{issue.kind}"}>{label(issue.kind)}</span>
          <h2>{issue.name}</h2><p>{explanation(issue.kind)}</p>
          <dl>
            <dt>Step</dt><dd>{if issue.step_id == :null, do: "Run", else: issue.step_id}</dd><dt>
              Waiting
            </dt><dd>{age(issue.since_unix_ms, @page.as_of_unix_ms)}</dd>
          </dl>
          <.link navigate={issue_path(@base, @params, issue)} class="loom-button loom-button-primary">{action(
            issue.kind
          )} →</.link>
        </article>
      </div>
      <section class="loom-panel">
        <div class="loom-table-scroll">
          <table
            id="attention-table"
            class="loom-table"
            aria-label="Unresolved issues, oldest recorded issue first"
          >
            <thead>
              <tr>
                <th>Issue</th><th>Run / step</th><th>Issue age</th><th>Run age</th><th>
                  <span class="loom-muted">Review</span>
                </th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={issue <- @page.issues}
                id={"issue-#{issue.issue_id}"}
                data-workflow={issue.workflow_id}
              >
                <td>
                  <span class={"loom-attention-kind kind-#{issue.kind}"}>{label(issue.kind)}</span>
                  <small
                    :if={Map.get(issue, :current_reason) == :ready}
                    class="loom-attention-context"
                  >
                    Limits allow admission · resume required
                  </small>
                </td>
                <td>
                  <.link navigate={issue_path(@base, @params, issue)} class="loom-run-name">{issue.name}</.link>
                  <small class="loom-attention-context">{issue.host_run_id}<span :if={
                    issue.step_id != :null
                  }> · {issue.step_id}</span></small>
                </td>
                <td title={Components.timestamp(issue.since_unix_ms)}>
                  {age(issue.since_unix_ms, @page.as_of_unix_ms)}
                </td>
                <td title={Components.timestamp(issue.created_at_unix_ms)}>
                  {age(issue.created_at_unix_ms, @page.as_of_unix_ms)}
                </td>
                <td>
                  <.link navigate={issue_path(@base, @params, issue)} class="loom-button">{action(
                    issue.kind
                  )} →</.link>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        <div :if={@page.issues == []} id="attention-empty" class="loom-attention-empty">
          <h2>
            {if @params["attention_cursor"] in [nil, ""],
              do: "No unresolved issues here",
              else: "No more issues on this page"}
          </h2>
          <p class="loom-muted">
            {if @params["attention_cursor"] in [nil, ""],
              do: "New unresolved issues will appear here automatically.",
              else: "Issues may have been resolved. Refresh the inbox to see the current first page."}
          </p>
        </div>
        <div class="loom-pagination">
          <span>{@page.matching_issues} matching issues · Updated {Components.timestamp(
            @page.as_of_unix_ms
          )}</span>
          <.link
            :if={@params["attention_cursor"] not in [nil, ""]}
            patch={path(@base, Map.delete(@params, "attention_cursor"))}
            class="loom-button"
          >First page</.link>
          <.link
            :if={@page.has_more}
            patch={path(@base, Map.put(@params, "attention_cursor", @page.next_cursor))}
            class="loom-button"
          >Next →</.link>
        </div>
      </section>
    </div>
    """
  end
end
