# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.ScheduleComponents do
  @moduledoc false
  use Phoenix.Component
  alias Loom.Dashboard.{Live, Schedules}

  attr(:state, :map, required: true)
  attr(:params, :map, required: true)
  attr(:base, :string, required: true)

  def page(assigns) do
    schedules = if assigns.state.catalog, do: assigns.state.catalog.schedules, else: []
    enabled = Enum.filter(schedules, & &1.enabled)

    due =
      enabled
      |> Enum.map(& &1.next_due_unix_ms)
      |> Enum.filter(&is_integer/1)
      |> Enum.min(fn -> nil end)

    assigns =
      assign(assigns, catalog_rows: schedules, active_count: length(enabled), next_due: due)

    ~H"""
    <div id="schedules-page" class="loom-schedules">
      <header class="loom-schedule-heading">
        <div>
          <p class="loom-eyebrow">WORKFLOW OPERATIONS</p><h1>Cron jobs</h1>
          <p class="loom-muted">
            Recurring workflows on local-timezone cron expressions or UTC fixed intervals.
          </p>
        </div>
        <button
          :if={:create_schedule in @state.capabilities && idle?(@state, @params)}
          id="schedule-new"
          class="loom-button loom-button-primary"
          phx-click="schedule_new"
        >New schedule</button>
      </header>
      <div :if={@state.catalog} class="loom-stats" id="schedule-summary">
        <div class="loom-stat">
          <span>Schedules on this page</span><strong>{length(@catalog_rows)}</strong><small>{if @state.catalog.has_more,
            do: "More schedules on the next page",
            else: "Current workspace"}</small>
        </div>
        <div class="loom-stat">
          <span>Active</span><strong>{@active_count}</strong><small>Future occurrences enabled</small>
        </div>
        <div class="loom-stat">
          <span>Paused</span><strong>{length(@catalog_rows) - @active_count}</strong><small>Existing runs continue independently</small>
        </div>
        <div class="loom-stat loom-stat-time">
          <span>Next occurrence</span><strong>{if @next_due, do: time(@next_due), else: "—"}</strong><small>Earliest active schedule on this page · UTC</small>
        </div>
      </div>
      <section class="loom-panel" aria-label="Schedule catalog">
        <h2>Workspace schedules</h2>
        <p
          :if={@state.catalog && @state.catalog.schedules == []}
          id="schedules-empty"
          class="loom-muted"
        >
          No schedules on this page. New schedules start paused.
        </p>
        <div :if={@state.catalog} class="loom-schedule-list">
          <.link
            :for={schedule <- @state.catalog.schedules}
            patch={
              Schedules.path(@base, %{
                "workspace" => @params["workspace"],
                "schedule" => schedule.schedule_id,
                "schedule_after" => @params["schedule_after"]
              })
            }
            class={["loom-schedule-row", schedule.schedule_id == @params["schedule"] && "is-selected"]}
          >
            <span><strong>{schedule.name}</strong><small>{schedule.schedule_id}</small></span>
            <span><code>{cadence(schedule)}</code><small>{schedule.timezone}</small></span>
            <span><span class={"loom-badge #{if schedule.enabled, do: "status-completed", else: "status-pending"}"}>{enabled(
              schedule.enabled
            )}</span><small>{if schedule.enabled,
              do: time(schedule.next_due_unix_ms),
              else: "Future occurrences paused"}</small></span>
          </.link>
        </div>
        <nav class="loom-action-buttons" aria-label="Schedule pages">
          <.link
            :if={@params["schedule_after"] != ""}
            class="loom-button"
            patch={Schedules.path(@base, Map.delete(@params, "schedule_after"))}
          >First page</.link>
          <.link
            :if={@state.catalog && @state.catalog.has_more}
            id="schedules-next"
            class="loom-button"
            patch={
              Schedules.path(@base, Map.put(@params, "schedule_after", @state.catalog.next_cursor))
            }
          >Next schedules</.link>
        </nav>
      </section>
      <section
        :if={@state.snapshot}
        id="schedule-detail"
        class="loom-panel"
        data-revision={@state.snapshot.revision}
        data-enabled={to_string(@state.snapshot.enabled)}
      >
        <header class="loom-schedule-heading">
          <div>
            <h2>{@state.snapshot.name}</h2><p class="loom-muted">{@state.snapshot.schedule_id}</p>
          </div>
          <strong id="schedule-status">{enabled(@state.snapshot.enabled)}</strong>
        </header>
        <dl class="loom-schedule-facts">
          <dt>Cadence</dt><dd>{cadence(@state.snapshot)} · {@state.snapshot.timezone}</dd>
          <dt>Start</dt><dd>{time(@state.snapshot.start_at_unix_ms)}</dd>
          <dt>Next slot</dt><dd>
            {time(@state.snapshot.next_due_unix_ms)}{if !@state.snapshot.enabled, do: " · paused"}
          </dd>
          <dt>Missed slots</dt><dd>{policy(@state.snapshot)}</dd>
          <dt>Overlap</dt><dd>
            {overlap(Map.get(@state.snapshot, :overlap, :allow))}{if is_integer(
                                                                       Map.get(
                                                                         @state.snapshot,
                                                                         :buffered_sequence
                                                                       )
                                                                     ),
                                                                     do:
                                                                       " · occurrence #{@state.snapshot.buffered_sequence} waiting"}
          </dd>
          <dt>Revision</dt><dd>{@state.snapshot.revision}</dd>
          <dt>Automatic actor</dt><dd>{@state.snapshot.owner_actor_id}</dd>
        </dl>
        <p class="loom-muted">
          Pausing stops future automatic claims. Already claimed work continues. Resuming applies the missed-slot policy. Manual triggers work while paused and keep the same cadence.
        </p>
        <div :if={idle?(@state, @params)} class="loom-action-buttons">
          <button
            :if={:set_schedule in @state.capabilities}
            id="schedule-toggle"
            class="loom-button"
            phx-click="schedule_edit"
            phx-value-action={if @state.snapshot.enabled, do: "pause", else: "resume"}
            phx-value-revision={@state.snapshot.revision}
          >{if @state.snapshot.enabled, do: "Pause schedule", else: "Resume schedule"}</button>
          <button
            :if={:trigger_schedule in @state.capabilities}
            id="schedule-trigger"
            class="loom-button"
            phx-click="schedule_edit"
            phx-value-action="trigger"
            phx-value-revision={@state.snapshot.revision}
          >Trigger now</button>
        </div>
      </section>
      <p
        :if={@params["schedule"] != "" && !@state.snapshot && !@state.busy}
        id="schedule-missing"
        class="loom-muted"
      >
        This schedule is not available in this workspace.
      </p>
      <section
        :if={@state.draft || @state.notice || @state.receipt || @params["schedule_request"] != ""}
        id="schedule-request"
        class="loom-panel loom-capacity"
      >
        <p :if={@state.notice} id="schedule-notice" role="status">{@state.notice}</p>
        <form
          :if={@state.draft && !@state.command}
          id="schedule-form"
          phx-change="schedule_change"
          phx-submit="schedule_preview"
          phx-auto-recover="ignore"
        >
          <h2>{action_label(@state.action, @state.draft)}</h2>
          <div :if={@state.action == :create_schedule} class="loom-schedule-fields">
            <label for="schedule-template">Workflow template<select
              id="schedule-template"
              name="schedule[template]"
            >
              <option
                :for={template <- @state.draft.templates}
                value={template.id}
                selected={@state.fields["template"] == template.id}
              >
                {template.label}
              </option>
            </select></label>
            <label for="schedule-cadence">Cadence<select
              id="schedule-cadence"
              name="schedule[cadence]"
            >
              <option value="interval" selected={@state.fields["cadence"] not in ["cron", "once"]}>
                Fixed interval
              </option>
              <option value="cron" selected={@state.fields["cadence"] == "cron"}>
                Cron expression · local timezone
              </option>
              <option value="once" selected={@state.fields["cadence"] == "once"}>
                Run once at the start time
              </option>
            </select></label>
            <label hidden={@state.fields["cadence"] != "cron"} for="schedule-cron">
              Cron expression<input
                id="schedule-cron"
                name="schedule[cron]"
                required={@state.fields["cadence"] == "cron"}
                maxlength="256"
                value={@state.fields["cron"]}
                placeholder="0 */2 * * *"
              />
              <small>Minute, hour, day, month, weekday. Numbers, *, ranges, lists and steps. Dates through 2199. Missing local times are skipped; repeated times run twice.</small>
            </label>
            <label hidden={@state.fields["cadence"] != "cron"} for="schedule-timezone">
              Timezone<input
                id="schedule-timezone"
                name="schedule[timezone]"
                value={@state.fields["timezone"] || "UTC"}
                maxlength="128"
                placeholder="Europe/Paris"
              />
              <small>IANA name, for example Europe/Paris or America/New_York. Start and history timestamps are UTC.</small>
            </label>
            <label hidden={@state.fields["cadence"] in ["cron", "once"]} for="schedule-interval">Interval (seconds)<input
              id="schedule-interval"
              name="schedule[interval]"
              type="number"
              min="1"
              max="31536000"
              step="1"
              required={@state.fields["cadence"] not in ["cron", "once"]}
              value={@state.fields["interval"]}
            /></label>
            <label for="schedule-start">First slot (UTC)<input
              id="schedule-start"
              name="schedule[start]"
              type="datetime-local"
              step="1"
              required
              value={@state.fields["start"]}
            /></label>
            <label for="schedule-misfire">When slots are missed<select
              id="schedule-misfire"
              name="schedule[misfire]"
            >
              <option value="coalesce" selected={@state.fields["misfire"] == "coalesce"}>
                Run the latest slot
              </option>
              <option value="skip" selected={@state.fields["misfire"] == "skip"}>
                Skip if too late
              </option>
            </select></label>
            <label for="schedule-overlap">While the previous run is unfinished<select
              id="schedule-overlap"
              name="schedule[overlap]"
            >
              <option
                :for={{value, label} <- overlap_choices()}
                value={value}
                selected={Map.get(@state.fields, "overlap", "allow") == value}
              >
                {label}
              </option>
            </select></label>
            <label for="schedule-grace" hidden={@state.fields["misfire"] != "skip"}>Grace period (seconds)<input
              id="schedule-grace"
              name="schedule[grace]"
              type="number"
              min="0"
              step="1"
              value={@state.fields["grace"]}
              required={@state.fields["misfire"] == "skip"}
              readonly={@state.fields["misfire"] != "skip"}
            /></label>
          </div>
          <p :if={@state.action == :create_schedule} class="loom-muted">
            Created paused. Review the saved schedule before enabling automatic runs. The workflow template, input and timing cannot be edited after creation.
          </p>
          <label for="schedule-reason">Reason<textarea
            id="schedule-reason"
            name="schedule[reason]"
            required
            maxlength="4096"
          >{@state.fields["reason"]}</textarea></label>
          <div class="loom-action-buttons">
            <button type="button" class="loom-button" phx-click="schedule_clear">Cancel</button><button
              id="schedule-preview"
              type="submit"
              class="loom-button loom-button-primary"
            >Review request</button>
          </div>
        </form>
        <div :if={@state.command && !@state.confirmed} id="schedule-preview-panel">
          <h2>{action_label(@state.action, @state.draft)}</h2>
          <dl class="loom-schedule-facts">
            <dt>Instance</dt><dd>{@state.draft.instance_id}</dd>
            <dt>Schedule</dt><dd>{@state.command.schedule_id}</dd>
            <dt :if={@state.action != :create_schedule}>Workflow</dt><dd :if={
              @state.action != :create_schedule
            }>
              {@state.draft.name}
            </dd>
            <dt :if={@state.action != :create_schedule}>Expected revision</dt><dd :if={
              @state.action != :create_schedule
            }>
              {@state.command.expected_revision}
            </dd>
            <dt>Reason</dt><dd>{@state.command.reason}</dd>
          </dl>
          <dl :if={@state.action == :create_schedule} class="loom-schedule-facts">
            <dt>Template</dt><dd>{template_label(@state)}</dd><dt>Workflow</dt><dd>
              {@state.command.definition.name}
            </dd>
            <dt>Start (UTC)</dt><dd>{time(@state.command.start_at_unix_ms)}</dd>
            <dt>Cadence</dt><dd>{cadence(@state.command)} · {@state.command.timezone}</dd>
            <dt>Missed slots</dt><dd>{policy(@state.command)}</dd>
            <dt>Overlap</dt><dd>{overlap(Map.get(@state.command, :overlap, :allow))}</dd><dt>
              Definition version
            </dt><dd>
              {@state.command.definition.definition_version}
            </dd><dt>Policy version</dt><dd>{@state.command.definition.policy_version}</dd><dt>
              Initial state
            </dt><dd>
              Paused
            </dd>
          </dl>
          <p :if={@state.action == :set_schedule && @state.command.enabled}>
            Resuming can immediately claim a missed slot under this schedule’s policy. Future automatic work runs as its creating actor, subject to current authorization, budgets and capacity.
          </p>
          <p :if={@state.action == :set_schedule && !@state.command.enabled}>
            Pausing stops future automatic claims. Already claimed occurrences and running workflows continue.
          </p>
          <p :if={@state.action == :trigger_schedule}>
            Request one occurrence as your current actor. An accepted receipt confirms a durable request; check occurrence history for submission and the run for its outcome.
          </p>
          <div class="loom-action-buttons">
            <button class="loom-button" phx-click="schedule_clear">Cancel</button><button
              id="schedule-confirm"
              class="loom-button loom-button-primary"
              phx-click="schedule_confirm"
            >Confirm request</button>
          </div>
        </div>
        <p :if={@state.busy} id="schedule-progress" role="status">Saving schedule request…</p>
        <div
          :if={@state.receipt}
          id="schedule-receipt"
          data-revision={@state.receipt.revision}
          data-operation={@state.receipt.operation}
        >
          <h2>Saved schedule receipt</h2><p class="loom-muted">
            This records an accepted request. Current schedule state is shown above; occurrence history shows submission outcomes.
          </p>
          <dl class="loom-schedule-facts">
            <dt>Request</dt><dd>{@state.receipt.command_id}</dd><dt>Action</dt><dd>
              {receipt_action(@state.receipt.operation)}
            </dd>
            <dt>Revision</dt><dd>{@state.receipt.revision}</dd><dt>State at acceptance</dt><dd>
              {enabled(@state.receipt.enabled)}
            </dd>
            <dt>Actor</dt><dd>{@state.receipt.actor_id}</dd><dt>Reason</dt><dd>
              {@state.receipt.reason}
            </dd>
            <dt :if={@state.receipt[:sequence]}>Occurrence</dt><dd :if={@state.receipt[:sequence]}>
              #{@state.receipt.sequence}
            </dd>
          </dl>
        </div>
        <div
          :if={!@state.busy && (@state.confirmed || @params["schedule_request"] != "")}
          class="loom-action-buttons"
        >
          <button
            :if={
              @state.uncertain && @state.command && !@state.receipt &&
                @state.action in @state.capabilities
            }
            id="schedule-retry"
            class="loom-button"
            phx-click="schedule_retry"
          >Retry this request</button>
          <button id="schedule-close" class="loom-button" phx-click="schedule_clear">Close request</button>
        </div>
      </section>
      <section :if={@state.history} id="schedule-history" class="loom-panel">
        <h2>Occurrence history</h2><p class="loom-muted">
          Accepted means a workflow was submitted; its run records the execution outcome. Blocked and skipped occurrences are not automatically retried.
        </p>
        <p :if={@state.history.occurrences == []} id="schedule-history-empty">
          No occurrences on this page.
        </p>
        <article
          :for={occurrence <- @state.history.occurrences}
          id={"schedule-occurrence-#{occurrence.sequence}"}
          class="loom-schedule-occurrence"
          data-status={occurrence.status}
        >
          <header>
            <strong>#{occurrence.sequence} · {if occurrence.kind == :manual,
              do: "Manual trigger",
              else: "Scheduled slot"}</strong><span>{occurrence.status}</span>
          </header>
          <p>
            {time(
              if occurrence.kind == :manual,
                do: occurrence.recorded_at_unix_ms,
                else: occurrence.scheduled_for_unix_ms
            )} · Actor {occurrence.actor_id}
          </p>
          <p :if={occurrence[:missed_count] > 0}>Missed slots: {occurrence.missed_count}</p>
          <p :if={occurrence[:reason]}>Reason: {reason(occurrence.reason)}</p>
          <.link
            :if={is_binary(occurrence.workflow_id)}
            navigate={Live.run_path(@base, occurrence.workflow_id, Map.take(@params, ["workspace"]))}
            class="loom-button"
          >View run</.link>
          <p :if={occurrence[:workflow_withheld]}>Run access is unavailable.</p>
        </article>
        <nav class="loom-action-buttons" aria-label="Occurrence pages">
          <.link
            :if={@state.after_sequence > 0}
            id="schedule-history-older"
            class="loom-button"
            patch={
              Schedules.path(
                @base,
                Map.put(@params, "occurrence_after", to_string(max(@state.after_sequence - 20, 0)))
              )
            }
          >Older occurrences</.link>
          <.link
            :if={@state.history.has_more}
            class="loom-button"
            patch={
              Schedules.path(
                @base,
                Map.put(@params, "occurrence_after", to_string(@state.history.next_cursor))
              )
            }
          >Newer occurrences</.link>
          <.link
            :if={@params["occurrence_after"] != ""}
            class="loom-button"
            patch={Schedules.path(@base, Map.delete(@params, "occurrence_after"))}
          >Latest occurrences</.link>
        </nav>
      </section>
    </div>
    """
  end

  defp idle?(state, params),
    do: !state.draft && !state.command && !state.busy && params["schedule_request"] == ""

  defp enabled(true), do: "Enabled"
  defp enabled(false), do: "Paused"

  defp time(ms) when is_integer(ms) do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, time} -> Calendar.strftime(time, "%Y-%m-%d %H:%M:%S UTC")
      _ -> "#{ms} ms since Unix epoch"
    end
  end

  defp time(_), do: "—"
  @doc false
  def overlap_choices,
    do: [
      {"allow", "Start the next run anyway"},
      {"forbid", "Skip the next run"},
      {"buffer_one", "Start the next run when it finishes"},
      {"cancel_other", "Cancel it and start the next run"}
    ]

  @doc false
  def overlap(:forbid), do: "Skip a slot due while the previous run is unfinished"
  def overlap(:buffer_one), do: "Keep the newest due slot until the previous run finishes"
  def overlap(:cancel_other), do: "Cancel the previous run and start the newest due slot"
  def overlap(_), do: "Start every due slot"

  defp policy(%{misfire: :coalesce}), do: "Run only the latest due slot"

  defp policy(s),
    do: "Skip the latest slot if more than #{div(s.misfire_grace_ms, 1000)} seconds late"

  defp action_label(:create_schedule, _), do: "Create paused schedule"
  defp action_label(:trigger_schedule, _), do: "Trigger one occurrence"
  defp action_label(:set_schedule, %{choice: "resume"}), do: "Resume schedule"
  defp action_label(:set_schedule, _), do: "Pause schedule"
  defp receipt_action(:create_schedule), do: "Create paused schedule"
  defp receipt_action(:trigger_schedule), do: "Trigger occurrence"
  defp receipt_action(:set_schedule), do: "Change enabled state"

  defp cadence(%{once: true, start_at_unix_ms: at}),
    do: "Once at #{Loom.Dashboard.Components.timestamp(at)}"

  defp cadence(%{cron: expression}) when is_binary(expression), do: expression

  defp cadence(%{interval_ms: interval}) when is_integer(interval),
    do: "Every #{div(interval, 1000)} seconds"

  defp template_label(state),
    do: Enum.find(state.draft.templates, &(&1.id == state.fields["template"])).label

  defp reason(value) when is_binary(value), do: value
  defp reason(value), do: inspect(value)
end
