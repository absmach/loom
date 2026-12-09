# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.EvaluationComparison do
  @moduledoc false
  use Phoenix.Component
  alias Loom.Dashboard.Inspection
  alias Phoenix.LiveView.JS

  def load(resolver, access, selected, params) do
    if params["compare_step"] not in [nil, ""] or params["compare_attempt"] not in [nil, ""] do
      target = %{
        workflow_id: selected.target.workflow_id,
        step_id: params["compare_step"],
        attempt_id: params["compare_attempt"]
      }

      with {:ok, _} <-
             Loom.attempt(
               access.instance,
               access.context,
               target.workflow_id,
               target.step_id,
               target.attempt_id
             ),
           %{report: baseline, error: false} when not is_nil(baseline) <-
             Inspection.load(resolver, access, target) do
        %{baseline: target, panels: compare(baseline, selected), error: false}
      else
        _ -> %{baseline: target, panels: [], error: true}
      end
    end
  end

  # Both reports have already passed Inspection.validate/2. Panel IDs are host
  # identities; row labels are compared only when unique within each panel.
  def compare(baseline, selected) do
    before = checks(baseline)
    after_checks = checks(selected)

    for id <- Enum.uniq(Enum.map(before ++ after_checks, & &1.id)) do
      left = Enum.find(before, &(&1.id == id))
      right = Enum.find(after_checks, &(&1.id == id))
      relation = relation(left, right)
      left_items = if left, do: left.items, else: []
      right_items = if right, do: right.items, else: []

      rows =
        for label <- Enum.uniq(Enum.map(left_items ++ right_items, & &1.label)) do
          previous = Enum.filter(left_items, &(&1.label == label))
          current = Enum.filter(right_items, &(&1.label == label))
          ambiguous = length(previous) > 1 or length(current) > 1
          a = if ambiguous, do: nil, else: List.first(previous)
          b = if ambiguous, do: nil, else: List.first(current)

          %{label: label, before: a, after: b, change: change(a, b, relation, ambiguous)}
        end

      %{
        id: id,
        title: (right || left).title,
        relation: relation,
        environment: environment_relation(left, right),
        before: left && Map.get(left, :provenance),
        after: right && Map.get(right, :provenance),
        rows: rows
      }
    end
  end

  defp checks(report), do: Enum.filter(report.panels, &(&1.kind == :checks))
  defp relation(nil, _), do: "Panel added"
  defp relation(_, nil), do: "Panel absent from selected attempt"

  defp relation(left, right) do
    a = normalize_provenance(Map.get(left, :provenance))
    b = normalize_provenance(Map.get(right, :provenance))

    cond do
      is_nil(a) or is_nil(b) -> "Unknown provenance"
      a.evaluator != b.evaluator or a.version != b.version -> "Evaluator changed"
      a.subject_label != b.subject_label -> "Candidate types differ"
      a.source_attempt_id == b.source_attempt_id and a != b -> "Conflicting evaluation identity"
      a == b and left.items != right.items -> "Conflicting evaluation identity"
      a == b -> "Same recorded evaluation"
      environment_relation(left, right) == "Recorded environment differs" -> "Environment changed"
      a.subject_digest == b.subject_digest -> "Same candidate · same evaluator"
      true -> "Different candidate · same evaluator"
    end
  end

  defp environment_relation(left, right) do
    a = inventory(left)
    b = inventory(right)

    cond do
      a == [] or b == [] -> "Environment unknown on one or both sides"
      a == b -> "Recorded environment matches · partial inventory"
      true -> "Recorded environment differs"
    end
  end

  defp inventory(%{provenance: %{environment: entries}}) when is_list(entries),
    do: Enum.sort_by(entries, &{&1["kind"], &1["name"]})

  defp inventory(_), do: []

  defp normalize_provenance(nil), do: nil

  defp normalize_provenance(value),
    do: Map.put(value, :environment, inventory(%{provenance: value}))

  defp change(_, _, _, true), do: "Ambiguous check label"
  defp change(nil, _, _, _), do: "Added"
  defp change(_, nil, _, _), do: "Absent"

  defp change(a, b, relation, _) do
    cond do
      relation not in [
        "Same recorded evaluation",
        "Same candidate · same evaluator",
        "Different candidate · same evaluator"
      ] ->
        "Not comparable"

      a.status == :unknown or b.status == :unknown ->
        "Unknown outcome"

      a.status == :failed and b.status == :passed ->
        "Improved"

      a.status == :passed and b.status == :failed ->
        "Regressed"

      a.detail != b.detail ->
        "Outcome unchanged · detail changed"

      true ->
        "Unchanged"
    end
  end

  def options(run, target) do
    for step <- run.steps,
        step.kind == :operation,
        attempt <- step.attempts,
        {step.id, attempt.attempt_id} != {target.step_id, target.attempt_id} do
      %{
        value: Jason.encode!([step.id, attempt.attempt_id]),
        label: "#{step.id} · Attempt #{attempt.number}"
      }
    end
  end

  attr(:comparison, :any, default: nil)
  attr(:report, :map, required: true)
  attr(:run, :map, required: true)

  def panel(assigns) do
    assigns = assign(assigns, :options, options(assigns.run, assigns.report.target))

    selected =
      if assigns.comparison,
        do:
          Jason.encode!([
            assigns.comparison.baseline.step_id,
            assigns.comparison.baseline.attempt_id
          ]),
        else: ""

    assigns = assign(assigns, :selected, selected)

    ~H"""
    <details
      id={"evaluation-comparison-#{@report.target.attempt_id}"}
      class="loom-inspection-panel loom-evaluation-comparison"
      open={not is_nil(@comparison)}
      phx-mounted={JS.ignore_attributes("open")}
    >
      <summary>Compare evaluations</summary>
      <div class="loom-comparison-body">
        <form id="evaluation-comparison-form" phx-change="compare_evaluation">
          <label for="evaluation-baseline">Compare selected attempt with</label>
          <select id="evaluation-baseline" name="baseline">
            <option value="" selected={@selected == ""}>Choose an attempt</option>
            <option
              :if={@selected != "" and not Enum.any?(@options, &(&1.value == @selected))}
              value={@selected}
              selected
            >
              Bookmarked attempt
            </option>
            <option
              :for={option <- @options}
              value={option.value}
              selected={option.value == @selected}
            >
              {option.label}
            </option>
          </select>
        </form>
        <p class="loom-muted">
          Choices include the latest retained attempts shown in this run. Comparison reads recorded checks without running them again.
        </p>
        <p :if={@comparison && @comparison.error} role="status">
          Comparison evidence is currently unavailable.
        </p>
        <div :if={@comparison && !@comparison.error} id="evaluation-comparison-results">
          <dl class="loom-inspection-facts">
            <div>
              <dt>Baseline</dt><dd>
                {@comparison.baseline.step_id} · {@comparison.baseline.attempt_id}
              </dd>
            </div>
            <div>
              <dt>Selected</dt><dd>{@report.target.step_id} · {@report.target.attempt_id}</dd>
            </div>
          </dl>
          <p :if={@comparison.panels == []}>No recorded check panels to compare.</p>
          <section :for={panel <- @comparison.panels} class="loom-comparison-group">
            <h4>{panel.title}</h4><p class="loom-muted">{panel.relation}</p>
            <p class="loom-muted loom-comparison-environment">{panel.environment}</p>
            <ul class="loom-comparison-rows">
              <li :for={row <- panel.rows}>
                <strong>{row.label}</strong><span class="loom-comparison-change">{row.change}</span>
                <div :for={{label, item} <- [{"Baseline", row.before}, {"Selected", row.after}]}>
                  <span class="loom-muted">{label}</span>
                  <span :if={item} class={"loom-check-status is-#{item.status}"}>{String.capitalize(
                    to_string(item.status)
                  )}</span>
                  <span :if={is_nil(item)}>{if row.change == "Ambiguous check label",
                    do: "Ambiguous",
                    else: "Not recorded"}</span>
                  <p :if={item && item.detail != ""}>{item.detail}</p>
                </div>
              </li>
            </ul>
            <details
              id={"comparison-provenance-#{@report.target.attempt_id}-#{@comparison.baseline.attempt_id}-#{panel.id}"}
              class="loom-evaluation-provenance"
              phx-mounted={JS.ignore_attributes("open")}
            >
              <summary>Evaluation identities</summary>
              <dl class="loom-inspection-facts">
                <div :for={
                  {label, provenance} <- [
                    {"Baseline evaluation", panel.before},
                    {"Selected evaluation", panel.after}
                  ]
                }>
                  <dt>{label}</dt><dd :if={is_nil(provenance)}>Unknown</dd>
                  <dd :if={provenance}>
                    {provenance.evaluator} · {provenance.version}<br />{provenance.subject_label}: {provenance.subject_digest}<br />Source attempt: {provenance.source_attempt_id}<br />Recorded at: {DateTime.from_unix!(
                      provenance.recorded_at_unix_ms,
                      :millisecond
                    )
                    |> DateTime.to_iso8601()}
                    <Inspection.environment provenance={provenance} />
                  </dd>
                </div>
              </dl>
            </details>
          </section>
          <p class="loom-muted">
            Direction is baseline → selected, regardless of execution order. Outcomes do not grant approval. Matching evaluator versions do not establish matching environments.
          </p>
        </div>
      </div>
    </details>
    """
  end
end
