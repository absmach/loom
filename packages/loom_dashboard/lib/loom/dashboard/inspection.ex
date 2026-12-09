# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Inspection do
  @moduledoc false
  use Phoenix.Component
  alias Phoenix.LiveView.JS
  @target [:workflow_id, :step_id, :attempt_id]

  # The caller has already read this exact attempt with current native authority.
  # The host owns product access, redaction and any artifact storage or Git lookup.
  def load(resolver, access, target) do
    if function_exported?(resolver, :attempt_inspection, 2) do
      with {:ok, report} <- resolver.attempt_inspection(access, target),
           {:ok, report} <- validate(report, target),
           {:ok, _} <-
             Loom.attempt(
               access.instance,
               access.context,
               target.workflow_id,
               target.step_id,
               target.attempt_id
             ) do
        %{report: report, error: false}
      else
        _ -> unavailable()
      end
    end
  rescue
    _ -> unavailable()
  catch
    _, _ -> unavailable()
  end

  def validate(%{schema_version: 1, target: identity, panels: panels} = report, target) do
    with true <- Map.keys(report) |> Enum.sort() == Enum.sort([:schema_version, :target, :panels]),
         true <- Map.keys(identity) |> Enum.sort() == Enum.sort(@target),
         true <- identity == Map.take(target, @target),
         true <- Enum.all?(@target, &text?(identity[&1], 256)),
         true <- is_list(panels) and length(panels) <= 6,
         true <- Enum.all?(panels, &valid_panel?/1),
         true <- length(Enum.uniq_by(panels, & &1.id)) == length(panels),
         {:ok, encoded} <- Jason.encode(report),
         true <- byte_size(encoded) <= 32_768 do
      {:ok, report}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  def validate(_, _), do: :error

  defp valid_panel?(%{id: id, title: title, kind: kind} = panel) do
    text?(id, 64) and Regex.match?(~r/\A[a-zA-Z0-9_-]+\z/, id) and text?(title, 160) and
      case kind do
        :facts ->
          keys?(panel, [:id, :title, :kind, :items]) and
            items?(panel.items, fn item ->
              keys?(item, [:label, :value]) and text?(item.label, 160) and text?(item.value, 1024)
            end)

        :checks ->
          (keys?(panel, [:id, :title, :kind, :items]) or
             (keys?(panel, [:id, :title, :kind, :items, :provenance]) and
                provenance?(panel.provenance))) and
            items?(panel.items, fn item ->
              keys?(item, [:label, :status, :detail]) and text?(item.label, 160) and
                item.status in [:passed, :failed, :unknown] and optional_text?(item.detail, 1024)
            end)

        kind when kind in [:text, :diff] ->
          keys?(panel, [:id, :title, :kind, :text, :truncated]) and
            optional_text?(panel.text, 16_384) and is_boolean(panel.truncated) and
            length(String.split(panel.text, "\n")) <= 400

        _ ->
          false
      end
  rescue
    _ -> false
  end

  defp valid_panel?(_), do: false

  defp provenance?(nil), do: true

  defp provenance?(value) do
    fields = [
      :evaluator,
      :version,
      :subject_label,
      :subject_digest,
      :source_attempt_id,
      :recorded_at_unix_ms
    ]

    (keys?(value, fields) or
       (keys?(value, fields ++ [:environment]) and environment?(value.environment))) and
      text?(value.evaluator, 160) and text?(value.version, 160) and
      text?(value.subject_label, 160) and text?(value.source_attempt_id, 256) and
      is_binary(value.subject_digest) and
      Regex.match?(~r/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/, value.subject_digest) and
      is_integer(value.recorded_at_unix_ms) and value.recorded_at_unix_ms >= 0 and
      value.recorded_at_unix_ms <= 253_402_300_799_999
  end

  defp environment?(nil), do: true

  defp environment?(items) when is_list(items) and length(items) <= 8 do
    Enum.all?(items, fn item ->
      keys?(item, ["kind", "name", "version", "source"]) and
        item["kind"] in ["runtime", "tool", "dependency", "image"] and
        item["source"] in ["observed", "declared"] and
        text?(item["name"], 64) and text?(item["version"], 160)
    end) and
      length(Enum.uniq_by(items, &{&1["kind"], &1["name"]})) == length(items) and
      byte_size(Jason.encode!(items)) <= 2048
  end

  defp environment?(_), do: false

  defp keys?(value, keys) when is_map(value), do: Enum.sort(Map.keys(value)) == Enum.sort(keys)
  defp keys?(_, _), do: false

  defp items?(items, check),
    do: is_list(items) and length(items) <= 20 and Enum.all?(items, check)

  defp text?(value, max), do: optional_text?(value, max) and String.trim(value) != ""

  defp optional_text?(value, max),
    do: is_binary(value) and byte_size(value) <= max and String.valid?(value)

  defp unavailable, do: %{report: nil, error: true}

  attr(:inspection, :map, required: true)
  attr(:result_first, :boolean, default: false)

  def panel(assigns) do
    panels = if assigns.inspection.report, do: assigns.inspection.report.panels, else: []

    panels =
      if assigns.result_first,
        do: Enum.sort_by(panels, &if(&1.kind in [:text, :diff], do: 0, else: 1)),
        else: panels

    primary = if assigns.result_first, do: Enum.find(panels, &(&1.kind in [:text, :diff]))
    assigns = assign(assigns, panels: panels, primary_id: primary && primary.id)

    ~H"""
    <section
      id="attempt-inspection"
      class="loom-inspection"
      aria-labelledby="attempt-inspection-title"
    >
      <h3 id="attempt-inspection-title">Product evidence</h3>
      <p :if={@inspection.error} role="status" class="loom-muted">
        Product evidence is currently unavailable.
      </p>
      <div :if={@inspection.report} id={"inspection-#{@inspection.report.target.attempt_id}"}>
        <p class="loom-muted">
          Host-supplied evidence for this attempt. Inspection does not run checks again.
        </p>
        <p :if={@inspection.report.panels == []} class="loom-muted">
          No product evidence available for this attempt.
        </p>
        <details
          :for={panel <- @panels}
          id={"inspection-#{@inspection.report.target.attempt_id}-#{panel.id}"}
          class="loom-inspection-panel"
          open={panel.kind in [:facts, :checks] or panel.id == @primary_id}
          phx-mounted={JS.ignore_attributes("open")}
        >
          <summary>{panel.title}</summary>
          <dl :if={panel.kind == :facts} class="loom-inspection-facts">
            <div :for={item <- panel.items}>
              <dt>{item.label}</dt><dd>{item.value}</dd>
            </div>
          </dl>
          <ul :if={panel.kind == :checks} class="loom-inspection-checks">
            <li :for={item <- panel.items} data-status={item.status}>
              <div>
                <strong>{item.label}</strong><span class={"loom-check-status is-#{item.status}"}>{status(
                  item.status
                )}</span>
              </div>
              <p :if={item.detail != ""}>{item.detail}</p>
            </li>
          </ul>
          <details
            :if={panel.kind == :checks}
            id={"evaluation-#{@inspection.report.target.attempt_id}-#{panel.id}"}
            class="loom-evaluation-provenance"
            phx-mounted={JS.ignore_attributes("open")}
          >
            <summary>Evaluation details</summary>
            <p :if={is_nil(Map.get(panel, :provenance))} class="loom-muted">
              Unknown — evaluator version, candidate identity and source attempt were not recorded.
            </p>
            <dl :if={Map.get(panel, :provenance)} class="loom-inspection-facts">
              <div>
                <dt>Evaluator</dt><dd>{panel.provenance.evaluator}</dd>
              </div>
              <div>
                <dt>Evaluator version</dt><dd>{panel.provenance.version}</dd>
              </div>
              <div>
                <dt>{panel.provenance.subject_label}</dt><dd>{panel.provenance.subject_digest}</dd>
              </div>
              <div>
                <dt>Source attempt</dt><dd>{panel.provenance.source_attempt_id}</dd>
              </div>
              <div>
                <dt>Recorded at</dt><dd>{recorded_at(panel.provenance.recorded_at_unix_ms)}</dd>
              </div>
            </dl>
            <.environment :if={Map.get(panel, :provenance)} provenance={panel.provenance} />
            <p :if={Map.get(panel, :provenance)} class="loom-muted">
              Recorded by the host. A passed check does not approve this workflow.
            </p>
          </details>
          <div :if={panel.kind in [:text, :diff]} class="loom-inspection-text">
            <p :if={panel.truncated} class="loom-muted">Partial excerpt — some content is omitted.</p>
            <p :if={panel.text == ""} class="loom-muted">No text in this artifact.</p>
            <pre :if={panel.text != ""} tabindex="0" aria-label={panel.title}><code><span :for={line <- String.split(panel.text, "\n")} class={line_class(panel.kind, line)}>{line}{"\n"}</span></code></pre>
          </div>
        </details>
      </div>
    </section>
    """
  end

  attr(:provenance, :any, default: nil)

  def environment(assigns) do
    entries = if assigns.provenance, do: Map.get(assigns.provenance, :environment) || [], else: []
    assigns = assign(assigns, :entries, entries)

    ~H"""
    <div class="loom-evaluation-environment">
      <h4>Evaluation environment</h4>
      <p :if={@entries == []} class="loom-muted">Unknown — no environment inventory was recorded.</p>
      <dl :if={@entries != []} class="loom-inspection-facts">
        <div :for={entry <- @entries}>
          <dt>{entry["name"]}<small>{String.capitalize(entry["kind"])}</small></dt>
          <dd>{entry["version"]}<small>{String.capitalize(entry["source"])}</small></dd>
        </div>
      </dl>
      <p :if={@entries != []} class="loom-muted">
        Partial inventory recorded by the host. Unlisted components remain unknown.
        <span :if={Enum.any?(@entries, &(&1["source"] == "declared"))}>Declared versions are supplied configuration; observed versions were captured during execution.</span>
      </p>
    </div>
    """
  end

  defp recorded_at(value), do: value |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp status(:passed), do: "Passed"
  defp status(:failed), do: "Failed"
  defp status(:unknown), do: "Unknown"
  defp line_class(:diff, "+++" <> _), do: "loom-diff-meta"
  defp line_class(:diff, "---" <> _), do: "loom-diff-meta"
  defp line_class(:diff, "+" <> _), do: "loom-diff-added"
  defp line_class(:diff, "-" <> _), do: "loom-diff-removed"
  defp line_class(:diff, "@@" <> _), do: "loom-diff-meta"
  defp line_class(_, _), do: nil
end
