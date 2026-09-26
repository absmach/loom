defmodule Loom.Dashboard.ExecutionTimeline do
  @moduledoc false
  use Phoenix.Component
  alias Loom.Dashboard.{Components, Live, RunNavigation}
  @page_size 40
  def view("timeline"), do: "timeline"
  def view(_), do: "graph"
  def zoom(value) when value in ["1", "2", "4", "8"], do: String.to_integer(value)
  def zoom(_), do: 1

  def page(value) when is_binary(value) and byte_size(value) <= 6 do
    case Integer.parse(value) do
      {n, ""} when n >= 0 and n <= 100_000 -> n
      _ -> 0
    end
  end

  def page(_), do: 0

  def build(run, requested_page) do
    rows =
      Enum.flat_map(run.steps, fn step ->
        case step.attempts do
          [] ->
            [%{step: step.id, kind: step.kind, status: step.status, attempt: nil}]

          attempts ->
            Enum.map(attempts, &%{step: step.id, kind: step.kind, status: &1.status, attempt: &1})
        end
      end)

    times =
      for row <- rows,
          row.attempt,
          field <- [:queued_at_unix_ms, :started_at_unix_ms, :finished_at_unix_ms],
          value = Map.get(row.attempt, field),
          valid?(value),
          do: value

    times = if valid?(run[:created_at_unix_ms]), do: [run.created_at_unix_ms | times], else: times
    first = Enum.min(times, fn -> 0 end)
    last = Enum.max(times, fn -> first end)
    last_page = max(0, div(length(rows) - 1, @page_size))
    current = min(requested_page, last_page)

    %{
      rows:
        rows |> Enum.slice(current * @page_size, @page_size) |> Enum.map(&timed(&1, first, last)),
      first: first,
      last: last,
      has_time: times != [],
      total: length(rows),
      page: current,
      last_page: last_page,
      omitted:
        Enum.sum(
          Enum.map(
            run.steps,
            &max(0, Map.get(&1, :attempt_count, length(&1.attempts)) - length(&1.attempts))
          )
        ),
      ticks:
        if(last > first,
          do: for(i <- 0..4, do: %{position: i * 25, offset: div((last - first) * i, 4)}),
          else: [%{position: 0, offset: 0}]
        )
    }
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

  defp valid?(value), do: is_integer(value) and value >= 0
  defp position(value, first, last), do: (value - first) * 100 / max(1, last - first)

  attr(:run, :map, required: true)
  attr(:selected, :map, required: true)
  attr(:params, :map, required: true)
  attr(:base, :string, required: true)

  def panel(assigns) do
    assigns =
      assign(assigns,
        data: build(assigns.run, page(assigns.params["timeline_page"])),
        zoom: zoom(assigns.params["timeline_zoom"])
      )

    ~H"""
    <div id="execution-timeline" class="loom-execution-timeline">
      <div class="loom-timing-toolbar">
        <p class="loom-muted">Recorded engine timestamps · latest five attempts per step</p>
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
        Approval waits, model/tool spans and child runs are not timed here. Uncertain effects may outlive recorded engine execution.
      </p>
      <p :if={@data.omitted > 0} id="timeline-omitted" class="loom-action-notice">
        {@data.omitted} older attempts are outside this snapshot. Pages below cover snapshot rows only.
      </p>
      <p
        :if={get_in(@run, [:event_history, :truncated])}
        id="timeline-history-truncated"
        class="loom-muted"
      >
        Earlier workflow events have expired. This timeline uses recorded attempts, not reconstructed event spans.
      </p>
      <div class="loom-timing-legend">
        <span><i class="is-queue"></i>Queue</span><span><i class="is-execution"></i>Engine execution</span><span>● Recorded boundary</span>
      </div>
      <div class="loom-timing-scroll" tabindex="0" aria-label="Attempt timing chart">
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
                do: Components.duration(row.duration) <> " engine execution",
                else: "Duration —"}</small>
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
                title={"#{span.kind}: #{Components.duration(span.duration)}"}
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
      <div class="loom-pagination">
        <span>Page {@data.page + 1} of {@data.last_page + 1} · {@data.total} snapshot rows</span>
        <div>
          <.link
            :if={@data.page > 0}
            class="loom-button"
            patch={
              Live.run_path(
                @base,
                @run.workflow_id,
                Map.put(@params, "timeline_page", to_string(@data.page - 1))
              )
            }
          >Previous rows</.link>
          <.link
            :if={@data.page < @data.last_page}
            class="loom-button"
            patch={
              Live.run_path(
                @base,
                @run.workflow_id,
                Map.put(@params, "timeline_page", to_string(@data.page + 1))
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
