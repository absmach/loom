defmodule Loom.Dashboard.CohortTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  test "oversized cohorts preserve range controls without showing zero totals" do
    html =
      render_component(&Loom.Dashboard.Components.runs/1,
        aggregate: nil,
        cohort_error: :query_limit_exceeded,
        runs: [],
        base: "/loom",
        params: %{
          "q" => "",
          "status" => "",
          "after" => "",
          "cursor" => "",
          "from" => "2026-09-01T00:00:00",
          "to" => "2026-09-18T00:00:00"
        },
        next_cursor: "",
        has_more: false
      )

    assert html =~ "Choose a narrower time range"
    assert html =~ "run-range"
    refute html =~ "aggregate-total"
    refute html =~ "No runs found"
    refute html =~ "runs-table"
  end
end
