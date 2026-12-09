# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.InspectionTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Loom.Dashboard.Inspection
  @target %{workflow_id: "workflow", step_id: "step", attempt_id: "attempt"}
  defmodule BrokenHost do
    def attempt_inspection(%{mode: :raise}, _), do: raise("private host error")
    def attempt_inspection(%{mode: :throw}, _), do: throw(:private)
    def attempt_inspection(%{mode: :exit}, _), do: exit(:private)
    def attempt_inspection(_, _), do: {:error, "private"}
  end

  defp report(panels), do: %{schema_version: 1, target: @target, panels: panels}

  defp text,
    do: %{
      id: "source",
      title: "Source",
      kind: :diff,
      text: "@@ file @@\n-old\n+<script>alert(1)</script>",
      truncated: false
    }

  test "text is escaped and check outcomes remain explicit, including unknown" do
    panels = [
      text(),
      %{
        id: "facts",
        title: "Candidate",
        kind: :facts,
        items: [%{label: "Name", value: "<b>not HTML</b>"}]
      },
      %{
        id: "checks",
        title: "Checks",
        kind: :checks,
        items:
          for(
            status <- [:passed, :failed, :unknown],
            do: %{label: "Check", status: status, detail: "<script>bad</script>"}
          )
      }
    ]

    assert {:ok, value} = Inspection.validate(report(panels), @target)
    html = render_component(&Inspection.panel/1, inspection: %{report: value, error: false})
    assert html =~ "&lt;script&gt;"
    refute html =~ "<script>"
    assert html =~ "loom-diff-added"
    assert html =~ "loom-diff-removed"
    assert html =~ "Unknown"
    assert html =~ "Failed"
    assert html =~ "Passed"
  end

  test "identity, schema, duplicate IDs and extra payload fields fail closed" do
    valid = report([text()])

    for invalid <- [
          %{valid | target: %{@target | attempt_id: "another"}},
          %{valid | schema_version: 2},
          Map.put(valid, :secret, "private"),
          %{valid | target: Map.put(@target, :scope, "other")},
          %{valid | panels: [text(), text()]},
          %{valid | panels: [Map.put(text(), :html, "<b>raw</b>")]},
          %{valid | panels: [%{text() | kind: :html}]},
          %{valid | panels: [%{text() | id: "../../bad"}]},
          %{valid | panels: [%{text() | text: <<255>>}]},
          %{valid | panels: [%{text() | truncated: nil}]}
        ] do
      assert :error = Inspection.validate(invalid, @target)
    end
  end

  test "panels, rows, text bytes, lines and aggregate payload are bounded" do
    assert {:ok, _} =
             Inspection.validate(
               report([%{text() | text: String.duplicate("a", 16_384)}]),
               @target
             )

    assert :error =
             Inspection.validate(
               report([%{text() | text: String.duplicate("a", 16_385)}]),
               @target
             )

    assert :error =
             Inspection.validate(report([%{text() | text: String.duplicate("\n", 400)}]), @target)

    assert :error =
             Inspection.validate(
               report(for(n <- 1..7, do: %{text() | id: "panel-#{n}"})),
               @target
             )

    row = %{label: "x", value: "value"}
    facts = %{id: "facts", title: "Facts", kind: :facts, items: List.duplicate(row, 21)}
    assert :error = Inspection.validate(report([facts]), @target)

    assert :error =
             Inspection.validate(
               report([
                 %{text() | text: String.duplicate("a", 16_384)},
                 %{text() | id: "second", text: String.duplicate("b", 16_384)}
               ]),
               @target
             )

    bad = %{
      id: "checks",
      title: "Checks",
      kind: :checks,
      items: [%{label: "x", status: true, detail: ""}]
    }

    assert :error = Inspection.validate(report([bad]), @target)
  end

  test "legacy hosts do not load inspections and callback failures disclose nothing" do
    assert Inspection.load(__MODULE__, %{}, @target) == nil

    for mode <- [:raise, :throw, :exit, :error] do
      assert %{report: nil, error: true} =
               value = Inspection.load(BrokenHost, %{mode: mode}, @target)

      html = render_component(&Inspection.panel/1, inspection: value)
      assert html =~ "currently unavailable"
      refute html =~ "private"
    end
  end

  test "empty and explicitly partial reports are distinct" do
    empty = render_component(&Inspection.panel/1, inspection: %{report: report([]), error: false})
    assert empty =~ "No product evidence"

    partial =
      render_component(&Inspection.panel/1,
        inspection: %{report: report([%{text() | truncated: true}]), error: false}
      )

    assert partial =~ "Partial excerpt"
  end

  defp evaluation do
    %{
      id: "evaluation",
      title: "Recorded checks",
      kind: :checks,
      items: [%{label: "Check", status: :passed, detail: "Recorded"}],
      provenance: %{
        evaluator: "<script>evaluator</script>",
        version: "v1",
        subject_label: "Candidate SHA-256",
        subject_digest: String.duplicate("a", 64),
        source_attempt_id: "original-attempt",
        recorded_at_unix_ms: 1_700_000_000_000
      }
    }
  end

  test "evaluation details show recorded identity and time with escaped host labels" do
    assert {:ok, value} = Inspection.validate(report([evaluation()]), @target)
    html = render_component(&Inspection.panel/1, inspection: %{report: value, error: false})
    assert html =~ "Evaluation details"
    assert html =~ "&lt;script&gt;evaluator&lt;/script&gt;"
    refute html =~ "<script>"
    assert html =~ "original-attempt"
    assert html =~ "2023-11-14T22:13:20.000Z"
    assert html =~ String.duplicate("a", 64)
    assert html =~ "does not approve this workflow"
  end

  test "legacy checks and explicit absent provenance remain unknown" do
    for panel <- [Map.delete(evaluation(), :provenance), %{evaluation() | provenance: nil}] do
      assert {:ok, value} = Inspection.validate(report([panel]), @target)
      html = render_component(&Inspection.panel/1, inspection: %{report: value, error: false})
      assert html =~ "Unknown — evaluator version"
      refute html =~ "original-attempt"
      refute html =~ "2023-11-14"
    end
  end

  test "evaluation disclosure IDs cannot collide with a host panel ID" do
    panels = [
      evaluation(),
      %{id: "evaluation-provenance", title: "Another panel", kind: :facts, items: []}
    ]

    assert {:ok, value} = Inspection.validate(report(panels), @target)
    html = render_component(&Inspection.panel/1, inspection: %{report: value, error: false})
    ids = Regex.scan(~r/\bid="([^"]+)"/, html, capture: :all_but_first)
    assert length(ids) == length(Enum.uniq(ids))
  end

  test "provenance fields are bounded and incomplete or malformed metadata fails closed" do
    p = evaluation().provenance

    for invalid <- [
          [],
          %{},
          Map.delete(p, :source_attempt_id),
          Map.put(p, :url, "https://private"),
          %{p | evaluator: ""},
          %{p | evaluator: String.duplicate("x", 161)},
          %{p | version: <<255>>},
          %{p | subject_label: String.duplicate("x", 161)},
          %{p | source_attempt_id: String.duplicate("x", 257)},
          %{p | subject_digest: "../somewhere"},
          %{p | subject_digest: String.duplicate("a", 63)},
          %{p | recorded_at_unix_ms: -1},
          %{p | recorded_at_unix_ms: 1.5},
          %{p | recorded_at_unix_ms: 253_402_300_800_000}
        ] do
      assert :error =
               Inspection.validate(report([%{evaluation() | provenance: invalid}]), @target)
    end
  end

  test "environment inventory is bounded, typed, escaped and distinguishes observation from declaration" do
    observed = %{
      "kind" => "runtime",
      "name" => "Elixir",
      "version" => "1.19 <script>",
      "source" => "observed"
    }

    declared = %{
      "kind" => "dependency",
      "name" => "Policy rules",
      "version" => "v2",
      "source" => "declared"
    }

    panel = put_in(evaluation().provenance[:environment], [observed, declared])
    assert {:ok, valid} = Inspection.validate(report([panel]), @target)
    html = render_component(&Inspection.panel/1, inspection: %{report: valid, error: false})
    assert html =~ "Evaluation environment"
    assert html =~ "Observed"
    assert html =~ "Declared"
    assert html =~ "&lt;script&gt;"
    refute html =~ "<script>"
    assert html =~ "Partial inventory"

    for invalid <- [
          %{},
          [observed, observed],
          List.duplicate(observed, 9),
          [Map.put(observed, "secret", "hidden")],
          [Map.delete(observed, "source")],
          [%{observed | "kind" => "arbitrary"}],
          [%{observed | "source" => "inferred"}],
          [%{observed | "name" => " "}],
          [%{observed | "version" => ""}],
          [%{observed | "name" => String.duplicate("x", 65)}],
          [%{observed | "version" => String.duplicate("x", 161)}],
          [%{observed | "version" => <<255>>}],
          for(
            n <- 1..8,
            do: %{
              observed
              | "name" => "#{n}" <> String.duplicate("x", 63),
                "version" => String.duplicate("x", 160)
            }
          )
        ] do
      assert :error =
               Inspection.validate(
                 report([put_in(panel.provenance.environment, invalid)]),
                 @target
               )
    end

    for value <- [nil, []] do
      assert {:ok, valid} =
               Inspection.validate(report([put_in(panel.provenance.environment, value)]), @target)

      html = render_component(&Inspection.panel/1, inspection: %{report: valid, error: false})
      assert html =~ "no environment inventory was recorded"
    end
  end
end
