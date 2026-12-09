# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.ExecutionTimelineTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Loom.Dashboard.{ExecutionTimeline, RunNavigation}

  defp attempt(id, q, s, f, status \\ :completed),
    do: %{
      attempt_id: id,
      number: 1,
      status: status,
      queued_at_unix_ms: q,
      started_at_unix_ms: s,
      finished_at_unix_ms: f
    }

  defp step(id, attempts, kind \\ :operation),
    do: %{
      id: id,
      kind: kind,
      status: :completed,
      attempts: attempts,
      attempt_count: length(attempts)
    }

  defp run(steps),
    do: %{
      workflow_id: "fixture",
      created_at_unix_ms: 1000,
      steps: steps,
      event_history: %{truncated: false}
    }

  defp build(run, 0), do: ExecutionTimeline.from_page(history(run))

  defp history(run) do
    rows =
      Enum.flat_map(run.steps, fn step ->
        case step.attempts do
          [] ->
            [%{step: step.id, kind: step.kind, status: step.status, attempt: :null}]

          attempts ->
            Enum.map(attempts, &%{step: step.id, kind: step.kind, status: &1.status, attempt: &1})
        end
      end)

    times =
      for row <- rows,
          is_map(row.attempt),
          field <- [:queued_at_unix_ms, :started_at_unix_ms, :finished_at_unix_ms],
          value = row.attempt[field],
          is_integer(value),
          do: value

    times = [run.created_at_unix_ms | times]

    %{
      rows: rows,
      total_rows: length(rows),
      offset: 0,
      limit: 40,
      timing_bounds: %{first: Enum.min(times), last: Enum.max(times)},
      previous_cursor: :null,
      next_cursor: :null
    }
  end

  test "overlapping attempts share an absolute axis without inferring dependencies" do
    run =
      run([
        step("a", [attempt("a1", 1000, 1100, 1600)]),
        step("b", [attempt("b1", 1200, 1300, 1500)])
      ])

    data = build(run, 0)
    assert data.first == 1000
    assert data.last == 1600
    [a, b] = data.rows
    assert a.duration == 500
    assert b.duration == 200
    assert Enum.map(a.spans, & &1.kind) == [:queue, :execution]
    assert List.last(a.spans).left < List.last(b.spans).left

    assert List.last(a.spans).left + List.last(a.spans).width >
             List.last(b.spans).left + List.last(b.spans).width
  end

  test "retries remain separate and uncertainty never invents an end or present-time span" do
    a = attempt("old", 1000, 1100, 1200, :failed)
    b = %{attempt("new", 1250, 1300, :null, :uncertain) | number: 2}
    data = build(run([step("a", [a, b])]), 0)
    assert Enum.map(data.rows, & &1.attempt.attempt_id) == ["old", "new"]
    assert List.last(data.rows).duration == nil
    assert List.last(data.rows).note == "Finish not recorded"
    assert Enum.map(List.last(data.rows).spans, & &1.kind) == [:queue]
    assert data.last == 1300
  end

  test "waits and missing timestamps are untimed and zero duration requires equal real endpoints" do
    data =
      build(
        run([
          step("approval", [], :gate),
          step("waiting", []),
          step("missing", [attempt("m", :null, :null, :null)]),
          step("zero", [attempt("z", 1100, 1100, 1100)])
        ]),
        0
      )

    [gate, waiting, missing, zero] = data.rows
    assert gate.note == "Approval timing not recorded"

    for row <- [gate, waiting, missing] do
      assert row.spans == []
      assert row.points == []
      assert row.duration == nil
    end

    assert zero.duration == 0
    assert zero.spans == []
    assert length(zero.points) == 3
  end

  test "clock reversals do not become fabricated positive or zero intervals" do
    for a <- [attempt("a", 1200, 1100, 1400), attempt("a", 1000, 1300, 1200)] do
      [row] = build(run([step("a", [a])]), 0).rows
      assert row.spans == []
      assert row.points == []
      assert row.duration == nil
      assert row.note =~ "Timestamp order invalid"
    end
  end

  test "retained pages expose coverage and independent event expiry" do
    step = step("a", [attempt("a1", 1000, 1100, 1200)])
    run = %{run([step]) | event_history: %{truncated: true}}
    history = history(run)

    html =
      render_component(&ExecutionTimeline.panel/1,
        run: run,
        history: history,
        selected: step,
        params: %{},
        base: "/loom"
      )

    assert html =~ "retained attempts and waits"
    assert html =~ "Earlier workflow events have expired"
    assert html =~ "attempt=a1"
    refute html =~ "latest five"

    html =
      render_component(&ExecutionTimeline.panel/1,
        run: run,
        history: %{error: :stale_cursor},
        selected: step,
        params: %{},
        base: "/loom"
      )

    assert html =~ "Attempt history changed"
    assert html =~ "Refresh history"
    refute html =~ "timing-row-"
  end

  test "page geometry uses whole-history bounds and preserves opaque cursors" do
    run = run([step("a", [attempt("a1", 1100, 1150, 1200)])])

    page = %{
      history(run)
      | timing_bounds: %{first: 1000, last: 2000},
        offset: 40,
        total_rows: 90,
        previous_cursor: "previous",
        next_cursor: "next"
    }

    data = ExecutionTimeline.from_page(page)
    assert data.page == 1
    assert data.last_page == 2
    assert data.previous_cursor == "previous"
    assert List.last(hd(data.rows).spans).width == 5
    for bad <- [nil, %{}, "100", "0"], do: assert(ExecutionTimeline.zoom(bad) == 1)
  end

  test "approval bars use recorded endpoints and distinguish outcome from execution" do
    wait = %{
      state: :closed,
      started_at_unix_ms: 1100,
      finished_at_unix_ms: 1700,
      exit_status: :completed,
      occurrence: 1,
      omitted_occurrences: 0,
      earlier_history_unknown: false
    }

    page = history(run([step("accept", [], :gate)]))
    row = %{hd(page.rows) | status: :completed} |> Map.put(:approval_wait, wait)
    page = %{page | rows: [row], timing_bounds: %{first: 1000, last: 1700}}
    [timed] = ExecutionTimeline.from_page(page).rows
    assert timed.duration == 600
    assert [%{kind: :approval, duration: 600}] = timed.spans
    assert timed.note == "Approved"
    assert Enum.map(timed.points, & &1.name) == ["Approval wait started", "Approval wait ended"]

    for {status, label} <- [
          {:cancelled, "Wait ended · Cancelled"},
          {:rejected, "Rejected"},
          {:uncertain, "Wait ended · Uncertain"}
        ] do
      changed = %{row | approval_wait: %{wait | exit_status: status}}
      assert hd(ExecutionTimeline.from_page(%{page | rows: [changed]}).rows).note == label
    end
  end

  test "open, legacy and reversed approval intervals never fabricate durations" do
    page = history(run([step("accept", [], :gate)]))

    base = %{
      state: :open,
      started_at_unix_ms: 1100,
      finished_at_unix_ms: :null,
      exit_status: :null,
      occurrence: 1,
      omitted_occurrences: 0,
      earlier_history_unknown: false
    }

    for {wait, note, points} <- [
          {base, "Waiting for approval · end not recorded", 1},
          {%{base | state: :closed, started_at_unix_ms: :null, finished_at_unix_ms: 1200},
           "Approval start not recorded", 1},
          {%{base | state: :closed, finished_at_unix_ms: 1000},
           "Timestamp order invalid; interval unavailable", 0}
        ] do
      row = Map.put(hd(page.rows), :approval_wait, wait)

      [timed] =
        ExecutionTimeline.from_page(%{
          page
          | rows: [row],
            timing_bounds: %{first: 1000, last: 1200}
        }).rows

      assert timed.duration == nil
      assert timed.spans == []
      assert length(timed.points) == points
      assert timed.note == note
    end

    row =
      Map.put(hd(page.rows), :approval_wait, %{base | state: :closed, finished_at_unix_ms: 1100})

    [zero] =
      ExecutionTimeline.from_page(%{
        page
        | rows: [row],
          timing_bounds: %{first: 1000, last: 1100}
      }).rows

    assert zero.duration == 0
    assert zero.spans == []
  end

  test "approval row discloses latest-only and unknown historical coverage" do
    step = step("accept", [], :gate)
    run = run([step])
    page = history(run)

    base = %{
      state: :closed,
      started_at_unix_ms: 1000,
      finished_at_unix_ms: 1500,
      exit_status: :completed,
      occurrence: 3,
      omitted_occurrences: 2,
      earlier_history_unknown: false
    }

    for {wait, text} <- [
          {base, "Latest of 3 recorded waits"},
          {%{base | earlier_history_unknown: true}, "Earlier wait history unknown"}
        ] do
      row = Map.put(hd(page.rows), :approval_wait, wait)

      html =
        render_component(&ExecutionTimeline.panel/1,
          run: run,
          selected: step,
          params: %{},
          base: "/loom",
          history: %{page | rows: [row], timing_bounds: %{first: 1000, last: 1500}}
        )

      assert html =~ text
      assert html =~ "Approval wait"
      assert html =~ "is-approval"
      assert html =~ "step=accept"
      refute html =~ "attempt="
    end
  end

  defp wait_row(step, n, start, finish, kind \\ :dependency) do
    %{
      step: step,
      kind: :operation,
      status: :completed,
      attempt: :null,
      wait: %{
        wait_id: "#{step}-#{kind}-#{n}",
        kind: kind,
        occurrence: n,
        state: if(finish == :null, do: :open, else: :closed),
        started_at_unix_ms: start,
        finished_at_unix_ms: finish,
        exit_status: :ready,
        attempt_id: :null,
        omitted_occurrences: 0,
        earlier_history_unknown: false
      }
    }
  end

  defp timeline_page(run, rows, count \\ 2) do
    history(run)
    |> Map.merge(%{
      include_waits: true,
      rows: rows,
      total_rows: length(rows),
      step_timings: [
        %{
          step: "review",
          kind: :operation,
          status: :completed,
          retained_attempt_count: length(hd(run.steps).attempts),
          wait_coverage: %{
            dependency: %{
              retained_count: count,
              occurrence_count: count,
              omitted_occurrences: 0,
              earlier_history_unknown: false
            }
          }
        }
      ]
    })
  end

  test "repeated waits and retries expand with independent intervals and exact links" do
    step =
      step("review", [
        attempt("one", 1100, 1200, 1300),
        %{attempt("two", 1500, 1600, 1800) | number: 2}
      ])

    run = run([step])
    [a, b] = history(run).rows

    page =
      timeline_page(run, [
        wait_row("review", 1, 1000, 1050),
        a,
        wait_row("review", 2, 1350, 1450),
        b
      ])

    data = ExecutionTimeline.from_page(page)
    [group] = data.groups
    assert group.expanded
    assert length(group.children) == 4
    assert Enum.map(Enum.filter(data.rows, & &1.attempt), & &1.duration) == [100, 200]
    assert Enum.map(ExecutionTimeline.waits(page, "review"), & &1.duration) == [50, 100]
    # Summary keeps two separate dependency intervals and the actual gap before queue.
    dependencies = Enum.filter(group.spans, &(&1.kind == :dependency))
    assert length(dependencies) == 2

    assert hd(dependencies).left + hd(dependencies).width <
             Enum.find(group.spans, &(&1.kind == :queue)).left

    html =
      render_component(&ExecutionTimeline.panel/1,
        run: run,
        selected: step,
        history: page,
        params: %{},
        base: "/loom"
      )

    assert html =~ "data-timing-group=\"review\" open"
    assert html =~ "Expand all"
    assert html =~ "Collapse all"
    assert html =~ "wait=review-dependency-1"
    assert html =~ "attempt=one"
    refute html =~ "(latest)"

    inspector =
      render_component(&ExecutionTimeline.inspector_waits/1,
        history: page,
        step: step,
        params: %{"wait" => "review-dependency-1"}
      )

    assert inspector =~ "Step wait history"
    assert inspector =~ "loom-selected-wait"
    assert inspector =~ "data-wait-id=\"review-dependency-2\""
  end

  test "simple steps stay compact and partial pages disclose omitted and off-page evidence" do
    step = step("review", [attempt("one", 1200, 1300, 1400)])
    run = run([step])
    [a] = history(run).rows
    page = timeline_page(run, [wait_row("review", 1, 1000, 1100), a], 1)
    refute hd(ExecutionTimeline.from_page(page).groups).expanded
    partial = %{page | rows: [a]}
    assert hd(ExecutionTimeline.from_page(partial).groups).partial
    info = hd(page.step_timings)

    truncated = %{
      partial
      | step_timings: [
          %{
            info
            | wait_coverage: %{
                dependency: %{
                  retained_count: 64,
                  occurrence_count: 70,
                  omitted_occurrences: 6,
                  earlier_history_unknown: true
                }
              }
          }
        ]
    }

    group = hd(ExecutionTimeline.from_page(truncated).groups)
    assert group.expanded
    assert hd(group.coverage) =~ "6 earlier occurrences unavailable"
    assert hd(group.coverage) =~ "earlier history unknown"
    assert ExecutionTimeline.waits(partial, "review") == []
    assert ExecutionTimeline.waits(%{page | step_timings: []}, "review") == nil

    html =
      render_component(&ExecutionTimeline.inspector_waits/1,
        history: partial,
        step: step,
        params: %{"wait" => "off-page"}
      )

    assert html =~ "Selected wait is unavailable on this page"
  end

  test "retained dependency occurrences preserve open, missing, reversed and zero boundaries" do
    step = step("review", [])
    run = run([step])

    for {start, finish, duration, count} <- [
          {1000, :null, nil, 1},
          {:null, 1100, nil, 1},
          {1100, 1000, nil, 0},
          {1000, 1000, 0, 2}
        ] do
      page = timeline_page(run, [wait_row("review", 1, start, finish)], 1)
      [row] = ExecutionTimeline.from_page(page).rows
      assert row.duration == duration
      assert row.spans == []
      assert length(row.points) == count
    end
  end

  test "view state retains exact-target navigation without commands" do
    params = %{
      "execution_view" => "timeline",
      "timeline_cursor" => "opaque",
      "timeline_zoom" => "4",
      "step" => "a",
      "attempt" => "one",
      "batch" => "command"
    }

    kept = RunNavigation.keep(params, ["step", "attempt"])
    assert kept["execution_view"] == "timeline"
    assert kept["timeline_cursor"] == "opaque"
    assert kept["timeline_zoom"] == "4"
    assert kept["attempt"] == "one"
    refute Map.has_key?(kept, "batch")
    assert ExecutionTimeline.view("malformed") == "graph"
  end
end
