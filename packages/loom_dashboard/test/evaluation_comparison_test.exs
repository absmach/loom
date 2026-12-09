# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.EvaluationComparisonTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Loom.Dashboard.{EvaluationComparison, Inspection}

  defp report(attempt, status) do
    %{
      schema_version: 1,
      target: %{workflow_id: "run", step_id: "validate-#{attempt}", attempt_id: attempt},
      panels: [
        %{
          id: "checks",
          kind: :checks,
          title: "Validation <script>",
          items: [%{label: "Test <script>", status: status, detail: "Result <b>"}],
          provenance: %{
            evaluator: "Validator",
            version: "1",
            subject_label: "Tree",
            subject_digest: String.duplicate(if(attempt == "a", do: "a", else: "b"), 40),
            source_attempt_id: attempt,
            recorded_at_unix_ms: 0
          }
        }
      ]
    }
  end

  defp update(report, f), do: %{report | panels: Enum.map(report.panels, f)}

  test "environment changes prevent trend claims, ordering is immaterial and missing inventory stays unknown" do
    items = [
      %{"kind" => "runtime", "name" => "Elixir", "version" => "1.19", "source" => "observed"},
      %{"kind" => "dependency", "name" => "Rules", "version" => "1", "source" => "declared"}
    ]

    a = update(report("a", :failed), &put_in(&1.provenance[:environment], items))
    b = update(report("b", :passed), &put_in(&1.provenance[:environment], Enum.reverse(items)))

    assert [
             %{
               environment: "Recorded environment matches · partial inventory",
               rows: [%{change: "Improved"}]
             }
           ] = EvaluationComparison.compare(a, b)

    same = update(a, &put_in(&1.provenance.environment, Enum.reverse(items)))
    assert [%{relation: "Same recorded evaluation"}] = EvaluationComparison.compare(a, same)
    changed = update(b, &put_in(&1.provenance.environment, [%{hd(items) | "version" => "1.20"}]))

    assert [
             %{
               relation: "Environment changed",
               environment: "Recorded environment differs",
               rows: [%{change: "Not comparable"}]
             }
           ] = EvaluationComparison.compare(a, changed)

    missing =
      update(b, fn panel -> %{panel | provenance: Map.delete(panel.provenance, :environment)} end)

    assert [
             %{
               environment: "Environment unknown on one or both sides",
               rows: [%{change: "Improved"}]
             }
           ] = EvaluationComparison.compare(a, missing)

    legacy = report("a", :failed)
    explicit_nil = update(legacy, &put_in(&1.provenance[:environment], nil))

    assert [%{relation: "Same recorded evaluation"}] =
             EvaluationComparison.compare(legacy, explicit_nil)
  end

  test "matching recorded evaluator compares outcomes across repair steps in both directions" do
    a = report("a", :failed)
    b = report("b", :passed)
    assert {:ok, ^a} = Inspection.validate(a, a.target)

    assert [%{relation: "Different candidate · same evaluator", rows: [%{change: "Improved"}]}] =
             EvaluationComparison.compare(a, b)

    assert [%{rows: [%{change: "Regressed"}]}] = EvaluationComparison.compare(b, a)
    b = update(b, &put_in(&1.provenance.subject_digest, hd(a.panels).provenance.subject_digest))
    assert [%{relation: "Same candidate · same evaluator"}] = EvaluationComparison.compare(a, b)
  end

  test "unknown or changed evaluator identity never claims improvement" do
    a = report("a", :failed)
    b = report("b", :passed)

    for {changed, relation} <- [
          {update(b, &Map.delete(&1, :provenance)), "Unknown provenance"},
          {update(b, &put_in(&1.provenance.version, "2")), "Evaluator changed"},
          {update(b, &put_in(&1.provenance.evaluator, "Other")), "Evaluator changed"},
          {update(b, &put_in(&1.provenance.subject_label, "Other")), "Candidate types differ"},
          {update(b, &put_in(&1.provenance.source_attempt_id, "a")),
           "Conflicting evaluation identity"}
        ] do
      assert [%{relation: ^relation, rows: [%{change: "Not comparable"}]}] =
               EvaluationComparison.compare(a, changed)
    end
  end

  test "carried evidence is distinguished from a new evaluation and contradictory copies" do
    a = report("a", :passed)
    b = %{a | target: %{a.target | step_id: "candidate", attempt_id: "b"}}

    assert [%{relation: "Same recorded evaluation", rows: [%{change: "Unchanged"}]}] =
             EvaluationComparison.compare(a, b)

    b = update(b, &%{&1 | items: [%{hd(&1.items) | status: :failed}]})

    assert [%{relation: "Conflicting evaluation identity", rows: [%{change: "Not comparable"}]}] =
             EvaluationComparison.compare(a, b)
  end

  test "missing panels, duplicate labels, unknown outcomes and changed details stay explicit" do
    a = report("a", :failed)
    b = report("b", :unknown)
    assert [%{rows: [%{change: "Unknown outcome"}]}] = EvaluationComparison.compare(a, b)
    b = update(report("b", :failed), &%{&1 | items: [%{hd(&1.items) | detail: "different"}]})

    assert [%{rows: [%{change: "Outcome unchanged · detail changed"}]}] =
             EvaluationComparison.compare(a, b)

    b = update(b, &%{&1 | items: &1.items ++ &1.items})

    assert [%{rows: [%{change: "Ambiguous check label", before: nil, after: nil}]}] =
             EvaluationComparison.compare(a, b)

    b = update(b, &%{&1 | items: [%{hd(&1.items) | label: "New"}]})

    assert [%{rows: [%{change: "Absent"}, %{change: "Added"}]}] =
             EvaluationComparison.compare(a, b)

    assert [%{relation: "Panel added"}] = EvaluationComparison.compare(%{a | panels: []}, b)

    assert [%{relation: "Panel absent from selected attempt"}] =
             EvaluationComparison.compare(a, %{b | panels: []})

    assert [] = EvaluationComparison.compare(%{a | panels: []}, %{b | panels: []})
  end

  test "shared renderer escapes both sides and labels bookmarked attempts without inventing availability" do
    a = report("a", :failed)
    b = report("b", :passed)

    html =
      render_component(&EvaluationComparison.panel/1,
        report: b,
        run: %{steps: []},
        comparison: %{
          baseline: a.target,
          panels: EvaluationComparison.compare(a, b),
          error: false
        }
      )

    assert html =~ "Improved"
    assert html =~ "Bookmarked attempt"
    assert html =~ "validate-a"
    assert html =~ "validate-b"
    assert html =~ "&lt;script&gt;"
    assert html =~ "&lt;b&gt;"
    refute html =~ "<script>"

    html =
      render_component(&EvaluationComparison.panel/1,
        report: b,
        run: %{steps: []},
        comparison: %{baseline: a.target, panels: [], error: true}
      )

    assert html =~ "currently unavailable"
    refute html =~ "evaluation-comparison-results"
  end
end
