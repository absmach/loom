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

    %{
      rows:
        Enum.map(history.rows, fn row ->
          row = if row.attempt == :null, do: %{row | attempt: nil}, else: row
          timed(row, first, last)
        end),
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
    start = wait.started_at_unix_ms
    finish = wait.finished_at_unix_ms
    invalid = valid?(start) and valid?(finish) and finish < start
    measured = valid?(start) and valid?(finish) and not invalid

    spans =
      if measured and finish > start,
        do: [
          %{
            kind: :approval,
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
            {name, value} <- [{"Approval wait started", start}, {"Approval wait ended", finish}],
            valid?(value),
            do: %{name: name, at: value, left: position(value, first, last)}
          )

    note =
      cond do
        invalid -> "Timestamp order invalid; interval unavailable"
        not valid?(start) -> "Approval start not recorded"
        state == :open -> "Waiting for approval · end not recorded"
        wait.exit_status == :completed -> "Approved"
        wait.exit_status == :rejected -> "Rejected"
        true -> "Wait ended · " <> Components.label(wait.exit_status)
      end

    Map.merge(row, %{
      spans: spans,
      points: points,
      duration: if(measured, do: finish - start),
      note: note
    })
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

  defp wait_coverage(%{approval_wait: %{state: state} = wait}) when state in [:open, :closed] do
    cond do
      wait.earlier_history_unknown -> "Earlier wait history unknown"
      wait.omitted_occurrences > 0 -> "Latest of #{wait.occurrence} recorded waits"
      true -> nil
    end
  end

  defp wait_coverage(_), do: nil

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
        <p class="loom-muted">Recorded engine timestamps · retained attempt history</p>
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
        Gate rows show the latest recorded approval wait. Dependency waits, model/tool spans and child runs are not timed here.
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
        Earlier workflow events have expired. This timeline uses recorded attempts, not reconstructed event spans.
      </p>
      <div :if={@data} class="loom-timing-legend">
        <span><i class="is-queue"></i>Queue</span><span><i class="is-execution"></i>Engine execution</span><span><i class="is-approval"></i>Approval wait</span><span>● Recorded boundary</span>
      </div>
      <div :if={@data} class="loom-timing-scroll" tabindex="0" aria-label="Attempt timing chart">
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
          <div
            :for={row <- @data.rows}
            id={"timing-row-" <> Base.url_encode64(:erlang.term_to_binary({row.step, row.attempt && row.attempt.attempt_id}), padding: false)}
            class="loom-timing-row"
          >
            <.link
              class={[
                "loom-timing-label",
                @selected.id == row.step &&
                  (is_nil(row.attempt) || @params["attempt"] == row.attempt.attempt_id) &&
                  "is-selected"
              ]}
              data-timing-step={row.step}
              data-timing-attempt={if row.attempt, do: row.attempt.attempt_id}
              aria-current={
                if @selected.id == row.step &&
                     (is_nil(row.attempt) || @params["attempt"] == row.attempt.attempt_id),
                   do: "true"
              }
              patch={target_path(@base, @run.workflow_id, @params, row)}
            >
              <strong>{row.step}</strong>
              <span>{if row.attempt,
                do: "Attempt #{row.attempt.number}",
                else: Components.label(row.kind)} · {Components.label(row.status)}</span>
              <small>{if row.duration != nil,
                do:
                  Components.duration(row.duration) <>
                    if(row.kind == :gate, do: " approval wait", else: " engine execution"),
                else: "Duration —"}</small>
              <small :if={wait_coverage(row)}>{wait_coverage(row)}</small>
            </.link>
            <.link
              class="loom-timing-track"
              tabindex="-1"
              aria-label={"Inspect " <> row.step <> if(row.attempt, do: " attempt #{row.attempt.number}", else: "")}
              patch={target_path(@base, @run.workflow_id, @params, row)}
            >
              <span
                :for={span <- row.spans}
                class={"loom-timing-span is-#{span.kind}"}
                title={"#{Components.label(span.kind)}: #{Components.duration(span.duration)}"}
                style={"left: #{span.left}%; width: #{span.width}%"}
              ></span>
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
