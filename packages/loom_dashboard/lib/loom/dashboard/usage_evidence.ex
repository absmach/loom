# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.UsageEvidence do
  @moduledoc false
  use Phoenix.Component
  alias Phoenix.LiveView.JS
  alias Loom.Dashboard.{Components, Live, RunNavigation}

  defp value(value) when value in [nil, :null], do: "Unknown"
  defp value(value), do: to_string(value)

  defp page_path(base, params, workflow, cursor) do
    if workflow do
      Live.run_path(base, workflow, Map.put(params, "measurement_cursor", cursor)) <>
        "#measurement-contributors"
    else
      Live.path(base, Map.put(params, "usage_cursor", cursor)) <> "#usage-contributors"
    end
  end

  defp attempt_path(base, params, row, workflow) do
    context =
      if workflow, do: RunNavigation.keep(params, []), else: RunNavigation.from_list(params)

    Live.run_path(
      base,
      row.workflow_id,
      Map.merge(context, %{"tab" => "usage", "step" => row.step_id, "attempt" => row.attempt_id})
    ) <> "#selected-usage"
  end

  defp report_values(report) do
    for c <- Map.get(report, :counters, []), do: "#{c.name}: #{c.value} #{c.unit}"
  end

  attr(:page, :map, required: true)
  attr(:base, :string, required: true)
  attr(:params, :map, required: true)
  attr(:workflow_id, :any, default: nil)

  def contributors(assigns) do
    assigns =
      assign(
        assigns,
        :id,
        if(assigns.workflow_id, do: "measurement-contributors", else: "usage-contributors")
      )

    ~H"""
    <section id={@id} class="loom-usage-contributors" aria-label="Usage contributors">
      <h3>Contributing attempts</h3>
      <p :if={@page.status != :available} role="status">
        The accounting or readable cohort changed, or this page link is no longer valid. Return to the first page to inspect the current totals.
      </p>
      <div :if={@page.status == :available}>
        <p class="loom-muted">
          This page and the totals use the same observation. Every attempt appears once; child runs are separate. Showing {length(
            @page.entries
          )} attempts from position {@page.offset + 1}.
        </p>
        <p :if={@page.entries == []}>No contributing attempts.</p>
        <div
          :if={@page.entries != []}
          class="loom-table-scroll loom-contributor-scroll"
          tabindex="0"
          role="region"
          aria-label="Contributing attempt records"
        >
          <table class="loom-table">
            <thead>
              <tr>
                <th>Attempt</th><th>Execution</th><th>
                  {if @workflow_id, do: "Report", else: "Accounting"}
                </th><th>{if @workflow_id, do: "Reported counters", else: "Verified microunits"}</th><th :if={
                  !@workflow_id
                }>
                  Unresolved reservation
                </th><th :if={!@workflow_id}>Corrections</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @page.entries} data-attempt={row.attempt_id}>
                <td>
                  <.link patch={attempt_path(@base, @params, row, @workflow_id)}>{row.step_id} · attempt {row.number}</.link><small
                    :if={!@workflow_id}
                    class="loom-muted loom-truncated-id"
                    title={row.workflow_id}
                  >{row.workflow_id}</small>
                </td>
                <td>
                  <span class={"loom-badge status-#{row.status}"}>{Components.label(row.status)}</span>
                </td>
                <td>
                  {Components.label(
                    if @workflow_id, do: row.measurements.status, else: row.budget.status
                  )}
                </td>
                <td :if={@workflow_id}>
                  {if report_values(row.measurements) == [],
                    do: "No reported counters",
                    else: Enum.join(report_values(row.measurements), " · ")}
                </td>
                <td :if={!@workflow_id}>{value(row.budget.usage_microunits)}</td>
                <td :if={!@workflow_id}>
                  {if row.budget.status == :reserved,
                    do: value(row.budget.reserved_microunits),
                    else: "—"}
                </td>
                <td :if={!@workflow_id}>{Map.get(row.budget, :correction_count, 0)}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
      <nav class="loom-pagination" aria-label="Contributor pages">
        <.link
          :if={@page.status != :available or @page.offset > 0}
          class="loom-button"
          patch={page_path(@base, @params, @workflow_id, "")}
        >First page · refresh</.link>
        <.link
          :if={@page.status == :available && @page.has_more}
          class="loom-button"
          patch={page_path(@base, @params, @workflow_id, @page.next_cursor)}
        >Next attempts →</.link>
      </nav>
    </section>
    """
  end

  attr(:evidence, :map, required: true)

  def history(assigns) do
    assigns = assign(assigns, :history, assigns.evidence.usage_history)

    ~H"""
    <section id="usage-settlements" class="loom-usage-history">
      <h3>Settlement and corrections</h3>
      <p class="loom-muted">
        Selected attempt · retained accounting records, independent of event retention. Receipt fingerprints identify private host receipts; they are not receipt bodies or provider invoices.
      </p>
      <p :if={@history.status == :unsettled}>
        No verified settlement recorded. A reservation or token estimate does not establish a charge.
      </p>
      <p :if={@history.status == :history_limit_exceeded} role="status">
        Correction history is unavailable because its bound was exceeded.
      </p>
      <div :if={@history.status == :settled}>
        <dl class="loom-evidence-meta">
          <dt>Original verified charge</dt><dd>
            {value(@history.original_usage_microunits)} microunits
          </dd><dt>Effective verified charge</dt><dd>
            {value(@history.effective_usage_microunits)} microunits
          </dd>
        </dl>
        <details id={"settlement-#{@evidence.attempt_id}"} phx-mounted={JS.ignore_attributes("open")}>
          <summary>Original settlement receipt</summary><p class="loom-digest">
            SHA-256: {value(@history.original_receipt_fingerprint)}
          </p>
        </details>
        <p :if={@history.corrections == []} class="loom-muted">No accepted corrections.</p>
        <details
          :for={correction <- @history.corrections}
          id={"usage-correction-#{@evidence.attempt_id}-#{correction.number}"}
          phx-mounted={JS.ignore_attributes("open")}
        >
          <summary>
            Correction {correction.number} · {value(correction.previous_usage_microunits)} → {value(
              correction.usage_microunits
            )} microunits
          </summary>
          <dl class="loom-evidence-meta">
            <dt>Recorded at</dt><dd>{Components.timestamp(correction.corrected_at_unix_ms)}</dd><dt>
              Actor
            </dt><dd>{value(correction.actor_id)}</dd><dt>Command</dt><dd>
              {value(correction.command_id)}
            </dd><dt>Receipt SHA-256</dt><dd class="loom-digest">
              {value(correction.receipt_fingerprint)}
            </dd>
          </dl>
        </details>
      </div>
      <div :if={Map.get(@evidence, :usage_receipts)}>
        <p :if={@evidence.usage_receipts.error} role="status">
          Host accounting documents are currently unavailable.
        </p>
        <ul class="loom-artifact-list">
          <li :for={entry <- @evidence.usage_receipts.entries}>
            <.link :if={entry.status == :available} href={entry.path} class="loom-artifact-link">{entry.label} ↗</.link>
            <span :if={entry.status != :available}>{entry.label} · {entry.status}</span>
          </li>
        </ul>
      </div>
    </section>
    """
  end
end
