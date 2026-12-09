# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.SpanTimelineTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Loom.Dashboard.SpanTimeline

  defp span(id, parent \\ :null, start \\ 1100, finish \\ 1300) do
    %{
      span_id: id,
      parent_span_id: parent,
      kind: "tool",
      name: "lookup " <> id,
      status: if(finish == :null, do: "running", else: "completed"),
      clock: "producer_unix_ms",
      started_at_unix_ms: start,
      finished_at_unix_ms: finish,
      duration_ms: if(is_integer(finish) and finish >= start, do: finish - start, else: :null),
      depth: if(parent == :null, do: 0, else: 1),
      ordinal: 1,
      received_at_unix_ms: 1400
    }
  end

  defp page(spans),
    do: %{
      spans: spans,
      attempt_id: "attempt",
      total_spans: length(spans),
      span_limit_reached: false,
      activity_capture_limit_reached: false,
      capture_enabled: true
    }

  test "parents use explicit identity, with concurrent siblings and insertion interleaving" do
    spans = [
      span("a"),
      span("b"),
      span("a-child", "a"),
      span("b-child", "b"),
      span("a-other", "a")
    ]

    assert Enum.map(SpanTimeline.ordered(spans), & &1.span_id) == [
             "a",
             "a-child",
             "a-other",
             "b",
             "b-child"
           ]

    assert SpanTimeline.geometry(span("one"), 1000, 2000).width == 20
    assert SpanTimeline.geometry(span("two", :null, 1200, 1400), 1000, 2000).left == 20
  end

  test "missing ends, reversed clocks and remote clock offsets never fabricate intervals" do
    assert %{width: nil, finish: nil, note: "End not reported"} =
             SpanTimeline.geometry(span("open", :null, 1100, :null), 1000, 2000)

    assert %{width: nil, left: nil, note: "Producer clock order invalid"} =
             SpanTimeline.geometry(span("bad", :null, 1300, 1200), 1000, 2000)

    assert %{width: nil, left: nil, note: "Outside engine timing range"} =
             SpanTimeline.geometry(span("remote", :null, 0, 100), 1000, 2000)

    assert %{width: +0.0, left: 10.0, finish: 10.0} =
             SpanTimeline.geometry(span("zero", :null, 1100, 1100), 1000, 2000)
  end

  test "exact span routes escape producer labels and keep parent attempt identity" do
    record = %{span("span-1") | name: "<script>secret</script>"}

    html =
      render_component(&SpanTimeline.rows/1,
        page: page([record]),
        first: 1000,
        last: 2000,
        base: "/loom",
        run: "run",
        step: "draft",
        params: %{
          "step" => "draft",
          "attempt" => "attempt",
          "execution_view" => "timeline",
          "span" => "span-1"
        }
      )

    assert html =~ "span=span-1"
    assert html =~ "attempt=attempt"
    assert html =~ "data-timing-span=\"span-1\""
    assert html =~ "aria-current=\"true\""
    assert html =~ "&lt;script&gt;"
    refute html =~ "<script>"
  end

  test "legacy absence, selected missing span and coverage are explicit" do
    html =
      render_component(&SpanTimeline.inspector/1, page: page([]), params: %{"span" => "absent"})

    assert html =~ "No model/tool spans reported"
    assert html =~ "selected span is unavailable"
    refute html =~ "selected-span-evidence"

    assert SpanTimeline.load(%{}, %{}, %{}, %{}, %{
             "tab" => "logs",
             "execution_view" => "timeline",
             "attempt" => "a"
           }) == {:ok, nil}

    assert SpanTimeline.load(%{}, %{}, %{}, %{}, %{
             "execution_view" => "timeline",
             "attempt" => ""
           }) == {:ok, nil}
  end

  test "adapter observation clocks are distinguished from provider execution" do
    record = %{span("observed") | clock: "adapter_observed_unix_ms"}

    html =
      render_component(&SpanTimeline.inspector/1,
        page: page([record]),
        params: %{"span" => "observed"}
      )

    assert html =~ "Observed CLI interval"
    assert html =~ "Loom adapter wall clock"
    assert html =~ "not provider execution time"
    refute html =~ "Producer wall clock"
  end
end
