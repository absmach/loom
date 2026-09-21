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
end
