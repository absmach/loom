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

  test "overlapping attempts share an absolute axis without inferring dependencies" do
    run =
      run([
        step("a", [attempt("a1", 1000, 1100, 1600)]),
        step("b", [attempt("b1", 1200, 1300, 1500)])
      ])

    data = ExecutionTimeline.build(run, 0)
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
    data = ExecutionTimeline.build(run([step("a", [a, b])]), 0)
    assert Enum.map(data.rows, & &1.attempt.attempt_id) == ["old", "new"]
    assert List.last(data.rows).duration == nil
    assert List.last(data.rows).note == "Finish not recorded"
    assert Enum.map(List.last(data.rows).spans, & &1.kind) == [:queue]
    assert data.last == 1300
  end

  test "waits and missing timestamps are untimed and zero duration requires equal real endpoints" do
    data =
      ExecutionTimeline.build(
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
      [row] = ExecutionTimeline.build(run([step("a", [a])]), 0).rows
      assert row.spans == []
      assert row.points == []
      assert row.duration == nil
      assert row.note =~ "Timestamp order invalid"
    end
  end

  test "snapshot omissions and event retention stay explicit without reconstructing attempts" do
    step = %{step("a", [attempt("a1", 1000, 1100, 1200)]) | attempt_count: 8}
    run = %{run([step]) | event_history: %{truncated: true}}
    data = ExecutionTimeline.build(run, 0)
    assert data.omitted == 7

    html =
      render_component(&ExecutionTimeline.panel/1,
        run: run,
        selected: step,
        params: %{},
        base: "/loom"
      )

    assert html =~ "7 older attempts"
    assert html =~ "Earlier workflow events have expired"
    assert html =~ "timing-row-"
    assert html =~ "attempt=a1"
  end

  test "long snapshots page only forty rows and bound malformed page and zoom values" do
    run = run(for i <- 1..1024, do: step("step-#{i}", []))
    assert length(ExecutionTimeline.build(run, 0).rows) == 40
    last = ExecutionTimeline.build(run, 100_000)
    assert last.page == 25
    assert length(last.rows) == 24
    for bad <- [nil, %{}, "-1", "9999999", "2x"], do: assert(ExecutionTimeline.page(bad) == 0)
    for bad <- [nil, %{}, "100", "0"], do: assert(ExecutionTimeline.zoom(bad) == 1)
  end

  test "view state retains exact-target navigation without commands" do
    params = %{
      "execution_view" => "timeline",
      "timeline_page" => "2",
      "timeline_zoom" => "4",
      "step" => "a",
      "attempt" => "one",
      "batch" => "command"
    }

    kept = RunNavigation.keep(params, ["step", "attempt"])
    assert kept["execution_view"] == "timeline"
    assert kept["timeline_page"] == "2"
    assert kept["timeline_zoom"] == "4"
    assert kept["attempt"] == "one"
    refute Map.has_key?(kept, "batch")
    assert ExecutionTimeline.view("malformed") == "graph"
  end
end
