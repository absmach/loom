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
        group(entries, Map.get(metadata, hd(entries).step, hd(entries)), first, last)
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

  defp group(rows, info, first, last) do
    attempts =
      for row <- rows,
          row.attempt != nil,
          do: Map.put(row, :label, "Attempt #{row.attempt.number}")

    waits =
      for {field, kind, label} <- [
            {:dependency_wait, :dependency, "Dependency wait"},
            {:approval_wait, :approval, "Approval wait"}
          ],
          wait = info[field],
          is_map(wait),
          do: wait_item(info, wait, kind, label, first, last)

    children = waits ++ attempts
    children = if children == [], do: [Map.put(hd(rows), :label, "Step timing")], else: children
    total = info[:retained_attempt_count] || length(attempts)

    %{
      step: info.step,
      kind: info.kind,
      status: info.status,
      attempt: nil,
      children: children,
      shown_attempts: length(attempts),
      total_attempts: total,
      partial: length(attempts) < total,
      spans: for(item <- children, span <- item.spans, do: Map.put(span, :item, item)),
      points: for(item <- children, point <- item.points, do: Map.put(point, :item, item)),
      note:
        cond do
          length(attempts) < total ->
            "Showing #{length(attempts)} of #{total} attempts · use paging for more"

          Enum.any?(
            children,
            &(&1.note != nil and &1.note not in ["Approved", "Dependencies released"])
          ) ->
            "Expand for timing details"

          true ->
            nil
        end
    }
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

  defp selected?(row, selected, params) do
    selected.id == row.step and
      (is_nil(row.attempt) or params["attempt"] == row.attempt.attempt_id)
  end

  defp group_id(step), do: "timing-step-" <> Base.url_encode64(step, padding: false)

  defp item_title(item, kind, duration),
    do: item.label <> " · " <> Components.label(kind) <> ": " <> Components.duration(duration)

  defp valid?(value), do: is_integer(value) and value >= 0
  defp position(value, first, last), do: (value - first) * 100 / max(1, last - first)

  attr(:history, :any, default: nil)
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
        <p class="loom-muted">Recorded engine timestamps · retained attempts and latest waits</p>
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
        Expand a step to inspect its attempts and latest waits separately. Model/tool spans and child runs are not timed here.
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
        <span><i class="is-queue"></i>Queue</span><span><i class="is-execution"></i>Engine execution</span><span><i class="is-approval"></i>Approval wait</span><span><i class="is-dependency"></i>Dependency wait</span><span>● Recorded boundary</span>
      </div>
      <div :if={@data} class="loom-timing-scroll" tabindex="0" aria-label="Execution timing chart">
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
            id={group_id(group.step)}
            class="loom-timing-group"
            data-timing-group={group.step}
          >
            <summary
              class="loom-timing-row loom-timing-summary"
              aria-label={"Expand attempts and waits for " <> group.step}
            >
              <div class={["loom-timing-label", @selected.id == group.step && "is-selected"]}>
                <div class="loom-timing-step-name">
                  <span class="loom-timing-chevron" aria-hidden="true">▸</span>
                  <.link
                    patch={target_path(@base, @run.workflow_id, @params, group)}
                    data-timing-step={group.step}
                    aria-current={if @selected.id == group.step, do: "true"}
                  ><strong>{group.step}</strong></.link>
                </div>
                <span>{Components.label(group.status)}<span :if={group.total_attempts > 0}> · {group.total_attempts} {if group.total_attempts ==
                                                                                                                           1,
                                                                                                                         do:
                                                                                                                           "attempt",
                                                                                                                         else:
                                                                                                                           "attempts"}</span></span>
                <small :if={group.partial}>{group.shown_attempts} attempts on this page</small>
              </div>
              <div class="loom-timing-track">
                <.link
                  :for={span <- group.spans}
                  class={"loom-timing-span is-#{span.kind}"}
                  data-summary-attempt={span.item.attempt && span.item.attempt.attempt_id}
                  data-summary-wait={span.item[:wait_kind]}
                  patch={target_path(@base, @run.workflow_id, @params, span.item)}
                  title={item_title(span.item, span.kind, span.duration)}
                  aria-label={group.step <> " · " <> item_title(span.item, span.kind, span.duration)}
                  style={"left: #{span.left}%; width: #{span.width}%"}
                ><span class="loom-sr-only">{span.item.label}</span></.link>
                <.link
                  :for={point <- group.points}
                  class="loom-timing-point"
                  tabindex="-1"
                  patch={target_path(@base, @run.workflow_id, @params, point.item)}
                  style={"left: #{point.left}%"}
                  title={point.item.label <> " · " <> point.name <> ": " <> Components.iso(point.at)}
                  aria-label={group.step <> " · " <> point.item.label <> " · " <> point.name}
                >●</.link>
                <span :if={group.note} class="loom-timing-note">{group.note}</span>
              </div>
            </summary>
            <div class="loom-timing-children">
              <div
                :for={row <- group.children}
                class="loom-timing-row loom-timing-detail"
                data-timing-detail={row[:wait_kind] || "attempt"}
              >
                <.link
                  class={["loom-timing-label", selected?(row, @selected, @params) && "is-selected"]}
                  data-timing-step={row.step}
                  data-timing-attempt={row.attempt && row.attempt.attempt_id}
                  aria-current={if selected?(row, @selected, @params), do: "true"}
                  patch={target_path(@base, @run.workflow_id, @params, row)}
                >
                  <strong>{row.label}</strong>
                  <span>{if row[:wait_kind],
                    do:
                      if(row.wait.state == :not_recorded,
                        do: "Step wait",
                        else: "Latest recorded step wait"
                      ),
                    else: Components.label(row.status)}</span>
                  <small>{item_duration(row)}</small>
                  <small :if={row[:wait] && coverage(row.wait)}>{coverage(row.wait)}</small>
                </.link>
                <.link
                  class="loom-timing-track"
                  tabindex="-1"
                  aria-label={"Inspect " <> row.step <> " · " <> row.label}
                  patch={target_path(@base, @run.workflow_id, @params, row)}
                >
                  <span
                    :for={span <- row.spans}
                    class={"loom-timing-span is-#{span.kind}"}
                    title={item_title(row, span.kind, span.duration)}
                    style={"left: #{span.left}%; width: #{span.width}%"}
                  />
                  <span
                    :for={point <- row.points}
                    class="loom-timing-point"
                    style={"left: #{point.left}%"}
                    title={point.name <> ": " <> Components.iso(point.at)}
                  >●</span>
                  <span :if={row.note} class="loom-timing-note">{row.note}</span>
                  <span :for={point <- row.points} class="loom-sr-only">{point.name}: {Components.iso(
                    point.at
                  )}. </span>
                </.link>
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

  defp target_path(base, run_id, params, row) do
    Live.run_path(
      base,
      run_id,
      Map.merge(RunNavigation.keep(params, ["event_after"]), %{
        "step" => row.step,
        "attempt" => if(row.attempt, do: row.attempt.attempt_id),
        "pane" => "inspector",
        "tab" => "execution"
      })
    )
  end
end
