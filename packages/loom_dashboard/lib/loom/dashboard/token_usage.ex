# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.TokenUsage do
  @moduledoc false
  use Phoenix.Component
  alias Phoenix.LiveView.JS

  @metrics [
    {"input_tokens", "Input"},
    {"cached_input_tokens", "Cached input"},
    {"cache_creation_input_tokens", "Cache write input"},
    {"output_tokens", "Output"},
    {"reasoning_output_tokens", "Reasoning output"}
  ]
  def metrics, do: Enum.map(@metrics, fn {name, _} -> %{name: name, unit: "tokens"} end)

  defp label(name),
    do: Enum.find_value(@metrics, name, fn {key, label} -> if key == name, do: label end)

  defp value(:null), do: "Unknown"
  defp value(value), do: to_string(value)

  attr(:usage, :map, required: true)
  attr(:workflow_id, :string, required: true)

  attr(:base, :string, default: "/loom")
  attr(:params, :map, default: %{})

  def workflow(assigns) do
    ~H"""
    <section id="workflow-token-usage" class="loom-panel loom-token-usage">
      <details
        id={"workflow-token-usage-#{@workflow_id}"}
        open={@params["measurement_cursor"] not in [nil, ""]}
        phx-mounted={JS.ignore_attributes("open")}
      >
        <summary>Workflow token usage</summary>
        <p class="loom-muted">
          All retained attempts, including retries, repairs, failed and uncertain work.
          Reports survive activity pruning. These are unverified token counts, separate from charges.
        </p>
        <p :if={@usage.status != :available} class="loom-muted" role="status">
          Token totals are unavailable for this query. No partial totals are shown.
        </p>
        <div :if={@usage.status == :available}>
          <p class="loom-muted">
            {@usage.total_attempts} attempts · current retained workflow history.
          </p>
          <div class="loom-table-scroll" tabindex="0" role="region" aria-label="Workflow token totals">
            <table class="loom-model-table">
              <thead>
                <tr>
                  <th>Tokens</th><th>Reported sum</th><th>Total</th><th>Coverage</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={metric <- @usage.metrics} data-metric={metric.name}>
                  <td>{label(metric.name)}</td><td>{value(metric.reported_value)}</td><td>
                    {value(metric.total_value)}
                  </td>
                  <td>
                    {metric.reported_count} reported · {metric.not_applicable_count} not applicable · {metric.unknown_count} unknown · {metric.pending_count} pending · {metric.conflict_count} conflicting
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
          <p class="loom-muted">
            A reported sum covers available reports only. Totals stay unknown while relevant reports are missing,
            conflicting or work remains pending. Cache reads and writes are included in normalized input;
            do not add them again. Reasoning counts are not added to output.
          </p>
        </div>
        <Loom.Dashboard.UsageEvidence.contributors
          :if={Map.has_key?(@usage, :contributors)}
          page={@usage.contributors}
          base={@base}
          params={@params}
          workflow_id={@workflow_id}
        />
      </details>
    </section>
    """
  end

  attr(:report, :map, required: true)

  def attempt(assigns) do
    counters = Map.get(assigns.report, :counters, [])

    values =
      for {name, label} <- @metrics do
        count =
          Enum.find_value(counters, :null, fn c ->
            if c.name == name and c.unit == "tokens", do: c.value
          end)

        {label, count}
      end

    assigns = assign(assigns, :values, values)

    ~H"""
    <section id="attempt-token-report" class="loom-model-activity">
      <h3>Retained token report</h3>
      <p class="loom-muted">
        Selected attempt · survives activity pruning · unverified, separate from charges.
      </p>
      <p :if={@report.status == :not_applicable} class="loom-muted">
        The adapter declared token reporting not applicable to this attempt.
      </p>
      <p :if={@report.status in [:missing, :unknown]} class="loom-muted">
        Unknown — no usable absolute token report for this attempt.
      </p>
      <p :if={@report.status == :conflict} class="loom-activity-warning" role="status">
        Conflicting reports. This attempt contributes unknown usage to workflow totals.
      </p>
      <dl :if={@report.status == :reported} class="loom-evidence-meta">
        <%= for {label, count} <- @values do %>
          <dt>{label}</dt><dd>{value(count)}</dd>
        <% end %>
      </dl>
      <p :if={Map.has_key?(@report, :digest)} class="loom-muted loom-digest">
        Report fingerprint: {@report.digest}
      </p>
    </section>
    """
  end
end
