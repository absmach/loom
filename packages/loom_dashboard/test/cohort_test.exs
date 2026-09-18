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

  test "unavailable executor observations retain stored states without fabricated zeros" do
    html =
      render_component(&Loom.Dashboard.Components.execution/1,
        execution: %{
          status: :available,
          as_of_unix_ms: 1000,
          waiting_gates: 2,
          operations: [],
          local: %{
            status: :unavailable,
            as_of_unix_ms: :null,
            active: :null,
            queued: :null,
            max_workers: :null,
            limit_visible: false
          }
        }
      )

    assert html =~ "Local worker observations are unavailable"
    assert html =~ "Not shared by host policy"
    assert html =~ "Remote worker health and outstanding reservation totals are unknown"
    assert html =~ "—"
    refute html =~ "<strong>0</strong>"
  end

  test "an oversized execution projection has its own status" do
    html =
      render_component(&Loom.Dashboard.Components.execution/1,
        execution: %{status: :query_limit_exceeded}
      )

    assert html =~ "10,000-step, 256-operation-version"
    assert html =~ "Run totals remain available"
    refute html =~ "executor-active"
    refute html =~ "executor-operations"
  end
end
