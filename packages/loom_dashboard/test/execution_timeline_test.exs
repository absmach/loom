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

    assert html =~ "retained attempt history"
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
