# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.ModelActivity do
  @moduledoc false
  use Phoenix.Component

  @counts ~w(input_tokens cached_input_tokens cache_creation_input_tokens output_tokens reasoning_output_tokens)
  @keys ~w(schema_version category status usage)

  # Optional host metadata, interpreted only after the normal authorized activity
  # read and host redaction. Never infer counts from free text or legacy metadata.
  def rows(entries) do
    Enum.flat_map(entries, fn entry ->
      with :applied <- Map.get(entry, :redaction),
           metadata when is_map(metadata) <- Map.get(entry, :metadata),
           detail when is_map(detail) <- metadata["execution"],
           true <- valid?(detail) do
        [
          %{
            sequence: entry.sequence,
            category: detail["category"],
            status: detail["status"],
            provider: name(metadata["provider"]),
            model: name(metadata["model"]),
            attribution: attribution(metadata["model_attribution"]),
            stage: name(metadata["stage"]),
            usage: usage(detail["usage"])
          }
        ]
      else
        _ -> []
      end
    end)
  end

  defp valid?(detail) do
    detail["schema_version"] == 1 and
      detail["category"] in ~w(agent model tool) and
      detail["status"] in ~w(started completed failed cancelled) and
      Enum.all?(Map.keys(detail), &(&1 in @keys))
  end

  defp usage(%{"scope" => scope} = usage) when scope in ["step", "turn", "invocation"] do
    if Enum.all?(Map.keys(usage), &(&1 in ["scope" | @counts])) and
         Enum.all?(Map.drop(usage, ["scope"]), fn {_, value} ->
           is_integer(value) and value >= 0 and value <= 9_007_199_254_740_991
         end) and map_size(usage) > 1,
       do: usage
  end

  defp usage(_), do: nil

  defp name(value) when is_binary(value) and byte_size(value) in 1..160 do
    if String.valid?(value) and String.trim(value) != "", do: value, else: "Unknown"
  end

  defp name(_), do: "Unknown"

  defp attribution(%{"schema_version" => 1, "scope" => "invocation", "models" => models} = value)
       when map_size(value) == 3 and is_list(models) and length(models) in 1..8 do
    if Enum.all?(models, &model_name?/1) and
         length(Enum.uniq(models)) == length(models) and
         IO.iodata_length(:json.encode(value)) <= 2048,
       do: Enum.sort(models)
  end

  defp attribution(_), do: nil

  defp model_name?(value) when is_binary(value) and byte_size(value) in 1..160,
    do: String.valid?(value) and String.trim(value) != ""

  defp model_name?(_), do: false

  defp reported_models(nil), do: "Unknown"
  defp reported_models(models), do: Enum.join(models, ", ") <> " · invocation"

  attr(:activity, :map, required: true)

  def panel(assigns) do
    rows = rows(assigns.activity.entries)

    groups =
      rows
      |> Enum.group_by(&{&1.provider, &1.model, &1.attribution, &1.stage, &1.category, &1.status})
      |> Enum.sort_by(fn {_, entries} -> hd(entries).sequence end)

    incomplete =
      assigns.activity.gap || assigns.activity.page.gap ||
        assigns.activity.page.capture_limit_reached || assigns.activity.page.cursor_ahead ||
        Enum.any?(Enum.take(assigns.activity.entries, 1), &(&1.sequence > 1))

    assigns =
      assign(assigns,
        groups: groups,
        reports: Enum.filter(rows, & &1.usage),
        incomplete: incomplete
      )

    ~H"""
    <section id="model-activity" class="loom-model-activity" aria-label="Model and tool activity">
      <h3>Model and tool activity</h3>
      <p class="loom-muted">
        Selected attempt · retained activity only{if @activity.paused, do: " · paused"}.
        Counts describe recorded events, not unique calls. Search and level filters apply below.
      </p>
      <p :if={@groups == []} class="loom-muted">
        Structured model and tool activity is unavailable for this attempt.
      </p>
      <div
        :if={@groups != []}
        class="loom-table-scroll"
        tabindex="0"
        role="region"
        aria-label="Recorded execution events"
      >
        <table class="loom-model-table">
          <thead>
            <tr>
              <th>Provider</th><th>Configured model</th><th>Reported models</th><th>Stage</th><th>
                Activity
              </th><th>Events</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={{{provider, model, attribution, stage, category, status}, entries} <- @groups}>
              <td>{provider}</td><td>{model}</td><td>{reported_models(attribution)}</td><td>
                {stage}
              </td>
              <td>{String.capitalize(category)} · {String.capitalize(status)}</td><td>
                {length(entries)}
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      <p :if={@groups != []} class="loom-muted">
        Reported models come from provider evidence for that invocation, including subagents.
        Configuration alone does not establish which models ran; missing reports stay unknown.
      </p>
      <p :if={Enum.any?(@reports, &(&1.usage["scope"] == "step"))} class="loom-muted">
        Step token reports cover individual model steps. They may omit other calls and subagents;
        whole-attempt usage remains separate.
      </p>
      <h4>Reported token usage</h4>
      <p :if={@reports == []} id="token-usage-unknown" class="loom-muted">
        Unknown — no usable token report in this retained window.
      </p>
      <div
        :if={@reports != []}
        class="loom-table-scroll"
        tabindex="0"
        role="region"
        aria-label="Reported token usage"
      >
        <table class="loom-model-table" id="token-usage-reports">
          <thead>
            <tr>
              <th>Record / scope</th><th>Provider</th><th>Reported models</th><th>Input</th><th>
                Cached input
              </th><th>
                Cache write input
              </th><th>
                Output
              </th><th>Reasoning output</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={report <- @reports}>
              <td>#{report.sequence} · {report.usage["scope"]}</td><td>{report.provider}</td>
              <td>{reported_models(report.attribution)}</td>
              <td>{Map.get(report.usage, "input_tokens", "Unknown")}</td>
              <td>{Map.get(report.usage, "cached_input_tokens", "Unknown")}</td>
              <td>{Map.get(report.usage, "cache_creation_input_tokens", "Unknown")}</td>
              <td>{Map.get(report.usage, "output_tokens", "Unknown")}</td>
              <td>{Map.get(report.usage, "reasoning_output_tokens", "Unknown")}</td>
            </tr>
          </tbody>
        </table>
      </div>
      <p class="loom-muted">
        Provider reports are unverified and may overlap. Missing fields stay unknown; reports are not summed.
        Token counts do not establish a charge. When configured, verified usage and reservations appear in Operation budget.
      </p>
      <p
        :if={@incomplete}
        class="loom-activity-warning"
        role="status"
      >
        This activity window is incomplete. Earlier or uncaptured work may have additional usage.
      </p>
    </section>
    """
  end
end
