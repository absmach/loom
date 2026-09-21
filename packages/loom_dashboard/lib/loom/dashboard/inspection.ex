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
          keys?(panel, [:id, :title, :kind, :items]) and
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
  defp keys?(value, keys) when is_map(value), do: Enum.sort(Map.keys(value)) == Enum.sort(keys)
  defp keys?(_, _), do: false

  defp items?(items, check),
    do: is_list(items) and length(items) <= 20 and Enum.all?(items, check)

  defp text?(value, max), do: optional_text?(value, max) and String.trim(value) != ""

  defp optional_text?(value, max),
    do: is_binary(value) and byte_size(value) <= max and String.valid?(value)

  defp unavailable, do: %{report: nil, error: true}

  attr(:inspection, :map, required: true)

  def panel(assigns) do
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
          Host-supplied evidence for this attempt. Check results describe the recorded evaluation, not a new execution.
        </p>
        <p :if={@inspection.report.panels == []} class="loom-muted">
          No product evidence available for this attempt.
        </p>
        <details
          :for={panel <- @inspection.report.panels}
          id={"inspection-#{@inspection.report.target.attempt_id}-#{panel.id}"}
          class="loom-inspection-panel"
          open={panel.kind in [:facts, :checks]}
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
