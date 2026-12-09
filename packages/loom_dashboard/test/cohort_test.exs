# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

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

  test "telemetry unavailable states do not invent counters" do
    for {status, message} <- [
          not_configured: "not enabled",
          forbidden: "not shared",
          unavailable: "unavailable",
          counter_limit_exceeded: "integer range"
        ] do
      html =
        render_component(&Loom.Dashboard.Components.api_telemetry/1, telemetry: %{status: status})

      assert html =~ message
      refute html =~ "api-telemetry-table"
    end

    html =
      render_component(&Loom.Dashboard.Components.api_telemetry/1,
        telemetry: %{
          status: :available,
          started_at_unix_ms: 1000,
          as_of_unix_ms: 2000,
          series: [
            %{
              category: :query,
              operation: :get,
              count: 0,
              ok_count: 0,
              error_count: 0,
              exception_count: 0,
              mean_duration_us: :null
            }
          ]
        }
      )

    assert html =~ "Entire instance"
    assert html =~ "do not apply"
    assert html =~ "—"
    assert html =~ "ignore_attrs"
    assert html =~ "does not prove a workflow"
  end

  test "usage distinguishes verified zero, missing accounting and bounded refusal" do
    view = %{
      status: :available,
      as_of_unix_ms: 1000,
      total_attempts: 4,
      verified_count: 1,
      reserved_count: 1,
      unaccounted_count: 1,
      released_count: 1,
      denied_count: 0,
      overrun_count: 0,
      corrected_count: 1,
      correction_count: 2,
      verified_usage_microunits: 0,
      reserved_microunits: 20,
      total_usage_microunits: :null,
      complete: false
    }

    html = render_component(&Loom.Dashboard.Components.usage/1, usage: view)
    assert html =~ "Verified usage"
    doc = LazyHTML.from_fragment(html)
    assert doc |> LazyHTML.query("#usage-verified strong") |> LazyHTML.text() == "0"
    assert doc |> LazyHTML.query("#usage-reserved strong") |> LazyHTML.text() == "20"
    assert doc |> LazyHTML.query("#usage-total strong") |> LazyHTML.text() == "—"
    assert html =~ "Incomplete accounting coverage"
    assert html =~ "1 without accounting"
    assert html =~ "2 corrections across 1 attempts"
    assert html =~ "superseded attempts"

    for status <- [:query_limit_exceeded, :amount_limit_exceeded, :cohort_changed] do
      html = render_component(&Loom.Dashboard.Components.usage/1, usage: %{status: status})
      assert html =~ "Totals are unknown"
      refute html =~ "usage-total"
    end
  end

  test "finish history distinguishes empty buckets, unknown timestamps and unavailable totals" do
    query = %{from_unix_ms: 1000, before_unix_ms: 2000, bucket_ms: 400}
    empty = :loom_history.project([], query, 2001)
    html = render_component(&Loom.Dashboard.Components.finish_history/1, history: empty)
    assert html =~ "Finished runs"
    assert html =~ "including runs created earlier"
    assert html =~ "0.0"
    assert html =~ "—"
    assert html =~ "retry or continuation can change earlier buckets"
    assert html =~ "ignore_attrs"
    refute html =~ "history-coverage"

    incomplete = %{empty | complete: false, unplaced_terminal_count: 2}
    html = render_component(&Loom.Dashboard.Components.finish_history/1, history: incomplete)
    assert html =~ "2 readable matching terminal runs"
    assert html =~ "excluded from these buckets and totals"

    html =
      render_component(&Loom.Dashboard.Components.finish_history/1,
        history: nil,
        error: :query_limit_exceeded
      )

    assert html =~ "Totals are unknown"
    refute html =~ "history-total"
    refute html =~ "finish-buckets"
  end

  test "inventory distinguishes unavailable, hidden and empty reports without claiming zero workers" do
    for {status, text} <- [
          not_configured: "not configured",
          forbidden: "not shared",
          invalid_response: "invalid or oversized",
          unavailable: "unavailable"
        ] do
      html =
        render_component(&Loom.Dashboard.Components.executors/1, inventory: %{status: status})

      assert html =~ text
      refute html =~ "executor-inventory-table"
    end

    view = %{
      status: :available,
      freshness: :fresh,
      as_of_unix_ms: 1000,
      observed_at_unix_ms: 1000,
      stale_after_ms: 30000,
      executors: []
    }

    html = render_component(&Loom.Dashboard.Components.executors/1, inventory: view)
    assert html =~ "No visible executors"
    assert html =~ "time range do not filter this inventory"
    refute html =~ "executor-inventory-table"

    row = %{
      executor_id: "stale",
      name: "Stale executor",
      health: :unknown,
      reported_health: :healthy,
      freshness: :stale,
      observed_at_unix_ms: 1,
      active: :null,
      max_concurrency: :null
    }

    html =
      render_component(&Loom.Dashboard.Components.executors/1,
        inventory: %{view | executors: [row]}
      )

    assert html =~ "health-unknown"
    assert html =~ "Last report: Healthy"
    assert html =~ "—"
    refute html =~ "health-healthy"

    # Protocol timestamps are JSON-safe integers, a wider range than DateTime's
    # calendar. A far-future host clock must not crash the dashboard.
    far_future = %{row | observed_at_unix_ms: 9_007_199_254_740_991, freshness: :clock_skew}

    html =
      render_component(&Loom.Dashboard.Components.executors/1,
        inventory: %{
          view
          | observed_at_unix_ms: 9_007_199_254_740_991,
            freshness: :clock_skew,
            executors: [far_future]
        }
      )

    assert html =~ "9007199254740991 ms since epoch"
    assert html =~ "Clock skew"
  end

  test "unavailable executor observations retain stored states without fabricated zeros" do
    html =
      render_component(&Loom.Dashboard.Components.execution/1,
        execution: %{
          status: :available,
          as_of_unix_ms: 1000,
          waiting_gates: 2,
          operations: [],
          outstanding_reservations: %{status: :cohort_changed},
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
    assert html =~ "Remote worker health remains unknown"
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

  test "bounded reservation failure preserves unknown totals" do
    html =
      render_component(&Loom.Dashboard.Components.reservations/1,
        reservations: %{status: :query_limit_exceeded}
      )

    assert html =~ "Reservation history exceeds the attempt scan limit"
    assert html =~ "Totals are unknown"
    refute html =~ "reservations-held"
  end

  test "zero admission ceiling differs from unlimited and hidden" do
    view = %{
      status: :available,
      held: 2,
      released: 3,
      denied: 1,
      total_attempts: 6,
      held_by_state: %{queued: 0, running: 0, uncertain: 2},
      as_of_unix_ms: 1000,
      limit_kind: :finite,
      max_outstanding: 0
    }

    html = render_component(&Loom.Dashboard.Components.reservations/1, reservations: view)
    assert html =~ "<strong>0</strong>"
    refute html =~ "Unlimited"

    unlimited =
      render_component(&Loom.Dashboard.Components.reservations/1,
        reservations: %{view | limit_kind: :unlimited, max_outstanding: :null}
      )

    assert unlimited =~ "Unlimited"

    hidden =
      render_component(&Loom.Dashboard.Components.reservations/1,
        reservations: %{view | limit_kind: :hidden, max_outstanding: :null}
      )

    assert hidden =~ "Not shared by host policy"
    assert hidden =~ "—"
  end
end
