# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.SpanTimeline do
  @moduledoc false
  use Phoenix.Component
  alias Loom.Dashboard.{Components, Live, RunNavigation}

  def load(access, run, step, evidence, params) do
    if RunNavigation.tab(params) == "execution" and params["execution_view"] == "timeline" and
         params["attempt"] not in [nil, ""] and params["wait"] in [nil, ""] do
      with {:ok, spans} <-
             Loom.spans(
               access.instance,
               access.context,
               run.workflow_id,
               step.id,
               evidence.attempt_id
             ),
           {:ok, children} <-
             Loom.child_runs(
               access.instance,
               access.context,
               run.workflow_id,
               step.id,
               evidence.attempt_id
             ) do
        {:ok, Map.put(spans, :children, children)}
      end
    else
      {:ok, nil}
    end
  end

  # Only explicit parent IDs define this tree. API insertion order keeps parents
  # before children, but rendering is depth-first so siblings can overlap in time.
  def ordered(spans, parent \\ :null) do
    for span <- spans,
        span.parent_span_id == parent,
        item <- [span | ordered(spans, span.span_id)],
        do: item
  end

  def geometry(span, first, last) do
    start = span.started_at_unix_ms
    finish = span.finished_at_unix_ms
    invalid = is_integer(finish) and finish < start

    outside =
      start < first or start > last or (is_integer(finish) and (finish < first or finish > last))

    position = fn t -> (t - first) * 100 / max(1, last - first) end

    cond do
      invalid ->
        %{left: nil, width: nil, finish: nil, note: "Producer clock order invalid"}

      outside ->
        %{left: nil, width: nil, finish: nil, note: "Outside engine timing range"}

      finish == :null ->
        %{left: position.(start), width: nil, finish: nil, note: "End not reported"}

      true ->
        %{
          left: position.(start),
          width: position.(finish) - position.(start),
          finish: position.(finish),
          note: nil
        }
    end
  end

  def path(base, run, params, span) do
    Live.run_path(
      base,
      run,
      Map.merge(RunNavigation.keep(params, ["step", "attempt", "event_after"]), %{
        "span" => span.span_id,
        "wait" => nil,
        "tab" => "execution",
        "pane" => "inspector"
      })
    )
  end

  attr(:page, :map, required: true)
  attr(:first, :integer, required: true)
  attr(:last, :integer, required: true)
  attr(:step, :string, required: true)
  attr(:base, :string, required: true)
  attr(:run, :string, required: true)
  attr(:params, :map, required: true)

  def rows(assigns) do
    assigns =
      assign(
        assigns,
        :rows,
        Enum.map(ordered(assigns.page.spans), &{&1, geometry(&1, assigns.first, assigns.last)})
      )

    ~H"""
    <div
      :for={{span, timing} <- @rows}
      class="loom-timing-row loom-timing-span-row"
      data-span-record={span.span_id}
    >
      <.link
        class="loom-timing-label"
        style={"padding-left: #{52 + span.depth * 12}px"}
        data-timing-step={@step}
        data-timing-attempt={@page.attempt_id}
        data-timing-span={span.span_id}
        aria-current={if @params["span"] == span.span_id, do: "true"}
        patch={path(@base, @run, @params, span)}
      >
        <strong>{span.name}</strong>
        <span>{String.capitalize(span.kind)} · {if span.status == "running",
          do: "End not reported",
          else: String.capitalize(span.status)}</span>
        <small>{Components.duration(span.duration_ms)} {if span.clock == "adapter_observed_unix_ms",
          do: "observed",
          else: "reported"}</small>
      </.link>
      <.link
        class="loom-timing-track"
        tabindex="-1"
        patch={path(@base, @run, @params, span)}
        aria-label={"Inspect span " <> span.name}
      >
        <span
          :if={timing.width && timing.width > 0}
          class={"loom-timing-span is-#{span.kind}"}
          style={"left: #{timing.left}%; width: #{timing.width}%"}
        />
        <span
          :if={!is_nil(timing.left)}
          class={"loom-timing-point is-#{span.kind}-point"}
          style={"left: #{timing.left}%"}
        >●</span>
        <span
          :if={!is_nil(timing.finish)}
          class={"loom-timing-point is-#{span.kind}-point"}
          style={"left: #{timing.finish}%"}
        >●</span>
        <span :if={timing.note} class="loom-timing-note">{timing.note}</span>
      </.link>
    </div>
    <Loom.Dashboard.ChildRuns.rows
      :if={@page[:children]}
      page={@page.children}
      base={@base}
      spans={@page.spans}
      params={@params}
    />
    """
  end

  defp timestamp(value) when is_integer(value) do
    case DateTime.from_unix(value, :millisecond) do
      {:ok, time} -> DateTime.to_iso8601(time)
      _ -> Components.timestamp(value)
    end
  end

  defp timestamp(_), do: "—"

  attr(:page, :map, required: true)
  attr(:params, :map, required: true)

  def inspector(assigns) do
    selected = Enum.find(assigns.page.spans, &(&1.span_id == assigns.params["span"]))
    assigns = assign(assigns, :span, selected)

    ~H"""
    <section id="attempt-spans" class="loom-gate-summary loom-span-inspector">
      <h3>Instrumented calls <span class="loom-count">{@page.total_spans}</span></h3>
      <p>
        Reported call timing for this attempt. Only instrumented calls are covered; these reports do not establish engine outcomes or charges.
      </p>
      <p :if={@page.spans == []}>No model/tool spans reported for this attempt.</p>
      <p :if={@page.spans != [] and @params["span"] in [nil, ""]}>
        Select a model or tool row below the attempt in the timeline to inspect it.
      </p>
      <p :if={@params["span"] not in [nil, ""] and is_nil(@span)} role="status">
        The selected span is unavailable for this attempt.
      </p>
      <p :if={@page.span_limit_reached or @page.activity_capture_limit_reached} role="status">
        A capture limit was reached. Other calls or final observations may be missing.
      </p>
      <p :if={!@page.capture_enabled}>
        Activity capture is currently disabled. Existing retained reports remain readable.
      </p>
      <div :if={@span} id="selected-span-evidence">
        <h4>{@span.name}</h4>
        <dl class="loom-attempt-summary">
          <dt>Kind</dt><dd>{String.capitalize(@span.kind)}</dd>
          <dt>Reported outcome</dt><dd>
            {if @span.status == "running",
              do: "End not reported",
              else: String.capitalize(@span.status)}
          </dd>
          <dt>
            {if @span.clock == "adapter_observed_unix_ms", do: "Observed interval", else: "Duration"}
          </dt><dd>{Components.duration(@span.duration_ms)}</dd>
          <dt>Started</dt><dd>{timestamp(@span.started_at_unix_ms)}</dd>
          <dt>Ended</dt><dd>{timestamp(@span.finished_at_unix_ms)}</dd>
          <dt>Clock</dt><dd>
            {if @span.clock == "adapter_observed_unix_ms",
              do: "Loom adapter wall clock · milliseconds",
              else: "Producer wall clock · milliseconds"}
          </dd>
          <dt :if={@span.clock == "adapter_observed_unix_ms"}>Timing basis</dt>
          <dd :if={@span.clock == "adapter_observed_unix_ms"}>
            Observed CLI interval. Includes stream delivery and buffering; not provider execution time.
          </dd>
          <dt>Span ID</dt><dd>{@span.span_id}</dd>
          <dt>Parent span</dt><dd>
            {if @span.parent_span_id == :null, do: "None reported", else: @span.parent_span_id}
          </dd>
        </dl>
      </div>
      <p :if={@page[:children]} id="child-run-coverage">
        {@page.children.total_child_runs} declared child runs for this attempt.
        Child runs execute independently; open a child row to inspect its own timeline.
      </p>
      <p :if={@page[:children] && @page.children.total_child_runs == @page.children.retained_limit}>
        This attempt reached its child-run limit.
      </p>
    </section>
    """
  end
end
