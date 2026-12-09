# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.AttemptReport do
  @moduledoc false
  use Phoenix.Component
  alias Phoenix.LiveView.JS

  attr(:report, :map, required: true)
  attr(:attempt_id, :string, required: true)

  def panel(assigns) do
    ~H"""
    <section :if={@report.revision > 0} id="attempt-host-report" class="loom-model-activity">
      <h3>Retained attribution</h3>
      <p class="loom-muted">
        Reported by the host · revision {@report.revision} · survives activity pruning.
      </p>
      <p :if={@report.attribution.status != :reported} class="loom-muted">
        Attribution: {if @report.attribution.status == :not_applicable,
          do: "Not applicable",
          else: "Unknown"}
      </p>
      <dl :if={@report.attribution.status == :reported} class="loom-evidence-meta">
        <%= for identity <- @report.attribution.identities do %>
          <dt>{identity.kind}</dt>
          <dd>{identity.name}<span :if={Map.get(identity, :source)}> · {identity.source}</span></dd>
        <% end %>
      </dl>
      <p class="loom-muted">Identities describe this attempt; counts are not allocated per model.</p>
      <details id={"attempt-report-history-#{@attempt_id}"} phx-mounted={JS.ignore_attributes("open")}>
        <summary>Report history · {length(@report.history)} revisions</summary>
        <ol class="loom-report-history">
          <li :for={entry <- Enum.reverse(@report.history)} data-report-revision={entry.revision}>
            <strong>Revision {entry.revision}</strong>
            · {entry.actor_id}
            <time datetime={timestamp(entry.recorded_at_unix_ms)}>{timestamp(
              entry.recorded_at_unix_ms
            )}</time>
            <p>{entry.reason}</p>
            <p :if={Map.has_key?(entry, :measurements)}>
              Usage: {counters(entry.previous_measurements)} → {counters(entry.measurements)}
            </p>
            <p :if={Map.has_key?(entry, :attribution)}>
              Attribution: {identities(entry.attribution)}
            </p>
          </li>
        </ol>
      </details>
    </section>
    """
  end

  defp timestamp(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp counters(%{status: :reported, counters: counters}),
    do: Enum.map_join(counters, "; ", &"#{&1.name}: #{&1.value} #{&1.unit}")

  defp counters(%{status: status}), do: status |> to_string() |> String.replace("_", " ")

  defp identities(%{status: :reported, identities: identities}),
    do: Enum.map_join(identities, "; ", &"#{&1.kind}: #{&1.name}")

  defp identities(%{status: status}), do: status |> to_string() |> String.replace("_", " ")
end
