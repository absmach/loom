# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.ExecutionTimeline do
  @moduledoc false
  use Phoenix.Component
  alias Loom.Dashboard.{Components, Live, RunNavigation}
  @page_size 40
  def view("timeline"), do: "timeline"
  def view(_), do: "graph"
  def zoom(value) when value in ["1", "2", "4", "8"], do: String.to_integer(value)
  def zoom(_), do: 1

  def load(access, run, %{"execution_view" => "timeline"} = params) do
    if RunNavigation.tab(params) == "execution" do
      case Loom.attempts(access.instance, access.context, run.workflow_id,
             limit: @page_size,
             include_waits: true,
             cursor: params["timeline_cursor"] || ""
           ) do
        {:ok, history} -> {:ok, history}
        {:error, %{code: code}} when code in [:forbidden, :not_found] -> {:error, %{code: code}}
        {:error, %{code: code}} -> {:ok, %{error: code}}
      end
    else
      {:ok, nil}
    end
  end

  def load(_, _, _), do: {:ok, nil}

  def from_page(history) do
    first = history.timing_bounds.first
    last = history.timing_bounds.last
    has_time = valid?(first) and valid?(last)
    first = if has_time, do: first, else: 0
    last = if has_time, do: last, else: 0

    rows =
      Enum.map(history.rows, fn row ->
        row = if row.attempt == :null, do: %{row | attempt: nil}, else: row
        timed(row, first, last)
      end)

    metadata = Map.new(history[:step_timings] || [], &{&1.step, &1})

    groups =
      rows
      |> Enum.chunk_by(& &1.step)
      |> Enum.map(fn entries ->
        info = metadata[hd(entries).step] || hd(entries)
        total = info[:retained_attempt_count] || Enum.count(entries, & &1.attempt)
        cover = info[:wait_coverage] || %{}
        waits = Enum.reduce(Map.values(cover), 0, &(&1.retained_count + &2))
        repeated = Enum.any?(Map.values(cover), &(&1.occurrence_count > 1))
        expected = max(1, total + waits)

        %{
          step: info.step,
          kind: info.kind,
          status: info.status,
          attempt: nil,
          children: entries,
          attempts: total,
          waits: waits,
          expanded: total > 1 or repeated,
          partial: length(entries) < expected,
          shown: length(entries),
          total: expected,
          coverage: coverage_notes(cover),
          spans: for(row <- entries, span <- row.spans, do: Map.put(span, :row, row)),
          points: for(row <- entries, point <- row.points, do: Map.put(point, :row, row))
        }
      end)

    %{
      rows: rows,
      groups: groups,
      first: first,
      last: last,
      has_time: has_time,
      total: history.total_rows,
      page: div(history.offset, history.limit),
      last_page: max(0, div(history.total_rows - 1, history.limit)),
      previous_cursor: history.previous_cursor,
      next_cursor: history.next_cursor,
      ticks:
        if(last > first,
          do: for(i <- 0..4, do: %{position: i * 25, offset: div((last - first) * i, 4)}),
          else: [%{position: 0, offset: 0}]
        )
    }
  end

  defp history_error(:stale_cursor),
    do: "Attempt history changed. Refresh to browse the current retained attempts."

  defp history_error(:invalid_cursor),
    do: "This history page is unavailable. Refresh to start from the first page."

  defp history_error(:query_limit_exceeded),
    do: "Attempt history exceeds the read limit. No partial history is shown."

  defp history_error(_), do: "Attempt history is unavailable. Refresh to try again."

  defp history_path(base, id, params, cursor),
    do: Live.run_path(base, id, Map.put(params, "timeline_cursor", cursor))

  defp timed(%{wait: wait} = row, first, last) do
    wait_item(
      row,
      wait,
      wait.kind,
      Components.label(wait.kind) <> " wait · " <> to_string(wait.occurrence),
      first,
      last
    )
  end

  defp timed(
         %{attempt: nil, kind: :gate, approval_wait: %{state: state} = wait} = row,
         first,
         last
       )
       when state in [:open, :closed] do
    timed_wait(row, wait, :approval, first, last)
  end

  defp timed(%{attempt: nil} = row, _, _) do
    Map.merge(row, %{
      spans: [],
      points: [],
      duration: nil,
      note:
        if(row.kind == :gate,
          do: "Approval timing not recorded",
          else: "No recorded attempt timing"
        )
    })
  end

  defp timed(row, first, last) do
    a = row.attempt
    q = a[:queued_at_unix_ms]
    s = a[:started_at_unix_ms]
    f = a[:finished_at_unix_ms]
    recorded = Enum.filter([q, s, f], &valid?/1)
    invalid = recorded != Enum.sort(recorded)

    spans =
      if invalid,
        do: [],
        else:
          for(
            {kind, left, right} <- [{:queue, q, s}, {:execution, s, f}],
            valid?(left) and valid?(right) and right > left,
            do: %{
              kind: kind,
              left: position(left, first, last),
              width: position(right, first, last) - position(left, first, last),
              duration: right - left
            }
          )

    points =
      if invalid,
        do: [],
        else:
          for(
            {name, value} <- [{"Queued", q}, {"Started", s}, {"Finished", f}],
            valid?(value),
            do: %{name: name, at: value, left: position(value, first, last)}
          )

    note =
      cond do
        invalid -> "Timestamp order invalid; interval unavailable"
        recorded == [] -> "Timing not recorded"
        not valid?(s) -> "Start not recorded"
        not valid?(f) -> "Finish not recorded"
        not valid?(q) -> "Queue timing not recorded"
        true -> nil
      end

    Map.merge(row, %{
      spans: spans,
      points: points,
      note: note,
      duration: if(not invalid and valid?(s) and valid?(f), do: f - s)
    })
  end

  defp timed_wait(row, wait, kind, first, last) do
    label = if kind == :approval, do: "Approval", else: "Dependency"
    start = wait.started_at_unix_ms
    finish = wait.finished_at_unix_ms
    invalid = valid?(start) and valid?(finish) and finish < start
    measured = valid?(start) and valid?(finish) and not invalid

    spans =
      if measured and finish > start,
        do: [
          %{
            kind: kind,
            left: position(start, first, last),
            width: position(finish, first, last) - position(start, first, last),
            duration: finish - start
          }
        ],
        else: []

    points =
      if invalid,
        do: [],
        else:
          for(
            {name, value} <- [{label <> " wait started", start}, {label <> " wait ended", finish}],
            valid?(value),
            do: %{name: name, at: value, left: position(value, first, last)}
          )

    note =
      cond do
        invalid ->
          "Timestamp order invalid; interval unavailable"

        not valid?(start) ->
          label <> " start not recorded"

        wait.state == :open ->
          "Waiting for " <>
            if(kind == :approval, do: "approval", else: "dependencies") <> " · end not recorded"

        kind == :dependency and wait.exit_status in [:ready, :waiting_gate] ->
          "Dependencies released"

        kind == :approval and wait.exit_status == :completed ->
          "Approved"

        kind == :approval and wait.exit_status == :rejected ->
          "Rejected"

        true ->
          "Wait ended · " <> Components.label(wait.exit_status)
      end

    Map.merge(row, %{
      spans: spans,
      points: points,
      duration: if(measured, do: finish - start),
      note: note
    })
  end

  defp wait_item(info, wait, kind, label, first, last) do
    row = %{
      step: info.step,
      kind: info.kind,
      status: info.status,
      attempt: nil,
      wait_kind: kind,
      wait: wait,
      label: label
    }

    if wait.state in [:open, :closed],
      do: timed_wait(row, wait, kind, first, last),
      else:
        Map.merge(row, %{
          spans: [],
          points: [],
          duration: nil,
          note: label <> " timing not recorded"
        })
  end

  defp coverage(%{state: state} = wait) when state in [:open, :closed] do
    cond do
      wait.earlier_history_unknown -> "Earlier wait history unknown"
      wait.omitted_occurrences > 0 -> "Latest of #{wait.occurrence} recorded waits"
      true -> nil
    end
  end

  defp coverage(_), do: nil

  defp item_duration(row) do
    if row.duration == nil,
      do: "Duration —",
      else:
        Components.duration(row.duration) <> if(row[:wait_kind], do: " wait", else: " execution")
  end

  defp valid?(value), do: is_integer(value) and value >= 0
  defp position(value, first, last), do: (value - first) * 100 / max(1, last - first)

  attr(:history, :any, default: nil)
  attr(:spans, :any, default: nil)
  attr(:run, :map, required: true)
  attr(:selected, :map, required: true)
  attr(:params, :map, required: true)
  attr(:base, :string, required: true)

  def panel(assigns) do
    assigns =
      assign(assigns,
        data:
          if(is_map(assigns.history) and not Map.has_key?(assigns.history, :error),
            do: from_page(assigns.history)
          ),
        zoom: zoom(assigns.params["timeline_zoom"])
      )

    ~H"""
    <div id="execution-timeline" class="loom-execution-timeline">
      <div class="loom-timing-toolbar">
        <p class="loom-muted">Recorded engine timestamps · retained attempts and waits</p>
        <div class="loom-timing-expand">
          <button type="button" class="loom-button" data-timing-expand="all">Expand all</button>
          <button type="button" class="loom-button" data-timing-expand="none">Collapse all</button>
        </div>
        <nav aria-label="Timeline zoom">
          <.link
            :for={factor <- [1, 2, 4, 8]}
            class="loom-button"
            aria-current={if @zoom == factor, do: "true"}
            patch={
              Live.run_path(
                @base,
                @run.workflow_id,
                Map.put(@params, "timeline_zoom", to_string(factor))
              )
            }
          >{factor}×</.link>
        </nav>
      </div>
      <p class="loom-muted loom-timing-explanation">
        Queue and execution intervals use recorded endpoints. Open or missing intervals stay unmeasured.
        Expand a step to inspect its waits and attempts. Gaps preserve recorded boundaries. Select an attempt to inspect its reported model/tool spans. Child runs are not timed here.
        Uncertain effects may outlive recorded engine execution.
      </p>
      <div :if={!@data} id="timeline-error" class="loom-action-notice" role="status">
        <p>{history_error(@history && @history[:error])}</p>
        <.link
          id="timeline-refresh"
          class="loom-button"
          patch={history_path(@base, @run.workflow_id, @params, nil)}
        >Refresh history</.link>
      </div>
      <p
        :if={get_in(@run, [:event_history, :truncated])}
        id="timeline-history-truncated"
        class="loom-muted"
      >
        Earlier workflow events have expired. Attempt and wait timing is retained independently of these events.
      </p>
      <div :if={@data} class="loom-timing-legend">
        <span><i class="is-queue"></i>Queue</span><span><i class="is-execution"></i>Engine execution</span><span><i class="is-approval"></i>Approval wait</span><span><i class="is-dependency"></i>Dependency wait</span><span><i class="is-model"></i>Reported model</span><span><i class="is-tool"></i>Reported tool</span><span>● Recorded boundary</span>
      </div>
      <div
        :if={@data}
        class="loom-timing-scroll"
        tabindex="0"
        aria-label="Execution timing chart"
      >
        <div class="loom-timing-grid" style={"width: #{@zoom * 100}%"}>
          <div class="loom-timing-row loom-timing-axis">
            <span>{if @data.has_time,
              do: "From " <> Components.timestamp(@data.first),
              else: "No timestamps recorded"}</span>
            <div class="loom-timing-track">
              <span :for={tick <- @data.ticks} style={"left: #{tick.position}%"}>+{Components.duration(
                tick.offset
              )}</span>
            </div>
          </div>
          <details
            :for={group <- @data.groups}
            id={"timing-step-" <> Base.url_encode64(group.step, padding: false)}
            class="loom-timing-group"
            data-timing-group={group.step}
            open={
              group.expanded or (@selected.id == group.step and @params["attempt"] not in [nil, ""]) or
                (@selected.id == group.step and @params["wait"] not in [nil, ""])
            }
          >
            <summary
              class="loom-timing-row loom-timing-summary"
              data-timing-select={target_path(@base, @run.workflow_id, @params, group)}
              data-timing-step={group.step}
              aria-current={
                if @selected.id == group.step and @params["attempt"] in [nil, ""] and
                     @params["wait"] in [nil, ""],
                   do: "true"
              }
            >
              <div class="loom-timing-label">
                <strong><span class="loom-timing-chevron" aria-hidden="true">▸</span> {group.step}</strong>
                <span>{Components.label(group.status)}<span :if={group.attempts > 0}> · {group.attempts} {if group.attempts ==
                                                                                                               1,
                                                                                                             do:
                                                                                                               "attempt",
                                                                                                             else:
                                                                                                               "attempts"}</span><span :if={
                  group.waits > 0
                }> · {group.waits} {if group.waits == 1, do: "wait", else: "waits"}</span></span>
                <small :if={group.partial}>Showing {group.shown} of {group.total} records · use paging for more</small>
                <small :for={note <- group.coverage}>{note}</small>
              </div>
              <div class="loom-timing-track">
                <.link
                  :for={span <- group.spans}
                  class={"loom-timing-span is-#{span.kind}"}
                  style={"left: #{span.left}%; width: #{span.width}%"}
                  patch={target_path(@base, @run.workflow_id, @params, span.row)}
                  title={row_label(span.row) <> " · " <> Components.label(span.kind) <> ": " <> Components.duration(span.duration)}
                  aria-label={"Inspect " <> group.step <> " · " <> row_label(span.row)}
                ><span class="loom-sr-only">{row_label(span.row)}</span></.link>
                <.link
                  :for={point <- group.points}
                  class="loom-timing-point"
                  tabindex="-1"
                  style={"left: #{point.left}%"}
                  patch={target_path(@base, @run.workflow_id, @params, point.row)}
                  title={row_label(point.row) <> " · " <> point.name <> ": " <> Components.iso(point.at)}
                >●</.link>
              </div>
            </summary>
            <div class="loom-timing-children">
              <div :for={row <- group.children} class="loom-timing-record">
                <div
                  class="loom-timing-row loom-timing-detail"
                  data-timing-record={
                    if row[:wait], do: row.wait.wait_id, else: row.attempt && row.attempt.attempt_id
                  }
                >
                  <.link
                    class="loom-timing-label"
                    data-timing-step={row.step}
                    data-timing-attempt={row.attempt && row.attempt.attempt_id}
                    data-timing-wait={if row[:wait], do: row.wait.wait_id}
                    patch={target_path(@base, @run.workflow_id, @params, row)}
                    aria-current={if selected_row?(row, @selected, @params), do: "true"}
                  >
                    <strong>{row_label(row)}</strong>
                    <span>{if row[:wait], do: row.note, else: Components.label(row.status)}</span>
                    <small>{item_duration(row)}</small>
                    <small :if={row[:wait] && row.wait[:attempt_id] not in [nil, :null]}>Following attempt recorded</small>
                    <small :if={coverage(row[:wait] || row[:approval_wait])}>{coverage(
                      row[:wait] || row[:approval_wait]
                    )}</small>
                  </.link>
                  <.link
                    class="loom-timing-track"
                    tabindex="-1"
                    patch={target_path(@base, @run.workflow_id, @params, row)}
                    aria-label={"Inspect " <> row.step <> " · " <> row_label(row)}
                  >
                    <span
                      :for={span <- row.spans}
                      class={"loom-timing-span is-#{span.kind}"}
                      title={Components.label(span.kind) <> ": " <> Components.duration(span.duration)}
                      style={"left: #{span.left}%; width: #{span.width}%"}
                    />
                    <span
                      :for={point <- row.points}
                      class="loom-timing-point"
                      style={"left: #{point.left}%"}
                      title={point.name <> ": " <> Components.iso(point.at)}
                    >●</span>
                    <span :if={row.note && is_nil(row[:wait])} class="loom-timing-note">{row.note}</span>
                  </.link>
                </div>
                <Loom.Dashboard.SpanTimeline.rows
                  :if={@spans && row.attempt && @spans.attempt_id == row.attempt.attempt_id}
                  page={@spans}
                  step={row.step}
                  first={@data.first}
                  last={@data.last}
                  base={@base}
                  run={@run.workflow_id}
                  params={@params}
                />
              </div>
            </div>
          </details>
        </div>
      </div>
      <div :if={@data} class="loom-pagination">
        <span>Page {@data.page + 1} of {@data.last_page + 1} · {@data.total} retained rows</span>
        <div>
          <.link
            :if={@data.previous_cursor != :null}
            id="timeline-previous"
            class="loom-button"
            patch={
              Live.run_path(
                @base,
                @run.workflow_id,
                Map.put(@params, "timeline_cursor", @data.previous_cursor)
              )
            }
          >Previous rows</.link>
          <.link
            :if={@data.next_cursor != :null}
            id="timeline-next"
            class="loom-button"
            patch={
              Live.run_path(
                @base,
                @run.workflow_id,
                Map.put(@params, "timeline_cursor", @data.next_cursor)
              )
            }
          >Next rows</.link>
        </div>
      </div>
    </div>
    """
  end

  def waits(history, step) when is_map(history) do
    info = Enum.find(history[:step_timings] || [], &(&1.step == step))

    cond do
      is_nil(info) ->
        nil

      history[:include_waits] == true ->
        for row <- history.rows, row.step == step, is_map(row[:wait]), do: timed(row, 0, 1)

      true ->
        for {field, kind, label} <- [
              {:dependency_wait, :dependency, "Dependency wait"},
              {:approval_wait, :approval, "Approval wait"}
            ],
            wait = info[field],
            is_map(wait),
            do: wait_item(info, wait, kind, label, 0, 1)
    end
  end

  def waits(_, _), do: nil

  attr(:history, :any, default: nil)
  attr(:step, :map, required: true)

  attr(:params, :map, default: %{})
  attr(:base, :string, default: nil)
  attr(:run, :map, default: nil)

  def inspector_waits(assigns) do
    assigns = assign(assigns, :waits, waits(assigns.history, assigns.step.id))

    ~H"""
    <section id="step-wait-timing" class="loom-gate-summary loom-wait-history">
      <h3>Step wait history</h3>
      <p class="loom-muted">
        Recorded occurrences on this history page. Use timeline paging to inspect other retained waits.
      </p>
      <p :if={is_nil(@waits)} class="loom-muted">
        Step wait evidence is unavailable on this history page.
      </p>
      <p :if={@waits == []} class="loom-muted">No wait occurrences on this page.</p>
      <p
        :if={
          @params["wait"] not in [nil, ""] and
            not Enum.any?(@waits || [], &(&1.wait[:wait_id] == @params["wait"]))
        }
        class="loom-muted"
      >
        Selected wait is unavailable on this page. Return to its history page to inspect it.
      </p>
      <div
        :for={row <- @waits || []}
        data-step-wait={row.wait_kind}
        data-wait-id={row.wait[:wait_id]}
        class={["loom-wait-record", @params["wait"] == row.wait[:wait_id] && "loom-selected-wait"]}
      >
        <.link
          :if={@run && @base}
          class={["loom-attempt-link", @params["wait"] == row.wait[:wait_id] && "is-selected"]}
          aria-current={if @params["wait"] == row.wait[:wait_id], do: "true", else: "false"}
          patch={target_path(@base, @run.workflow_id, @params, row)}
        >
          <strong>{row.label}</strong><span>{row.note}</span>
          <span class="loom-mono">{item_duration(row)}</span>
        </.link>
        <div
          :if={!@run || !@base}
          class={["loom-attempt-link", @params["wait"] == row.wait[:wait_id] && "is-selected"]}
        >
          <strong>{row.label}</strong><span>{row.note}</span>
          <span class="loom-mono">{item_duration(row)}</span>
        </div>
        <dl class="loom-attempt-summary">
          <dt>Duration</dt><dd>{item_duration(row)}</dd>
          <dt>Started</dt><dd>{Components.timestamp(row.wait.started_at_unix_ms)}</dd>
          <dt>Ended</dt><dd>{Components.timestamp(row.wait.finished_at_unix_ms)}</dd>
          <dt :if={row.wait[:attempt_id] not in [nil, :null]}>Following attempt</dt>
          <dd :if={row.wait[:attempt_id] not in [nil, :null]}>
            <.link
              :if={@run && @base}
              patch={
                Live.run_path(
                  @base,
                  @run.workflow_id,
                  Map.merge(@params, %{
                    "step" => row.step,
                    "attempt" => row.wait.attempt_id,
                    "wait" => nil,
                    "pane" => "inspector"
                  })
                )
              }
            >{row.wait.attempt_id} →</.link>
            <span :if={!@run || !@base}>{row.wait.attempt_id}</span>
          </dd>
        </dl>
        <p :if={coverage(row.wait)} class="loom-muted">{coverage(row.wait)}</p>
      </div>
    </section>
    """
  end

  defp row_label(%{wait: _, label: label}), do: label
  defp row_label(%{attempt: %{number: n}}), do: "Attempt #{n}"
  defp row_label(row), do: Components.label(row.kind)

  defp selected_row?(row, selected, params) do
    row.step == selected.id and
      cond do
        row[:wait] ->
          params["wait"] == row.wait[:wait_id]

        row.attempt ->
          params["wait"] in [nil, ""] and params["span"] in [nil, ""] and
            params["attempt"] == row.attempt.attempt_id

        true ->
          false
      end
  end

  defp coverage_notes(cover) do
    for {kind, c} <- cover,
        c.omitted_occurrences > 0 or c.earlier_history_unknown,
        do:
          Components.label(kind) <>
            " waits: " <>
            Enum.join(
              Enum.reject(
                [
                  if(c.omitted_occurrences > 0,
                    do: "#{c.omitted_occurrences} earlier occurrences unavailable"
                  ),
                  if(c.earlier_history_unknown, do: "earlier history unknown")
                ],
                &is_nil/1
              ),
              " · "
            )
  end

  defp target_path(base, run_id, params, row) do
    Live.run_path(
      base,
      run_id,
      Map.merge(RunNavigation.keep(params, ["event_after"]), %{
        "step" => row.step,
        "attempt" => if(row.attempt, do: row.attempt.attempt_id),
        "wait" => if(row[:wait], do: row.wait[:wait_id]),
        "pane" => "inspector",
        "tab" => "execution"
      })
    )
  end
end
