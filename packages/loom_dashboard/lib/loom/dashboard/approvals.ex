# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Approvals do
  @moduledoc false
  use Phoenix.Component
  alias Phoenix.LiveView.JS
  alias Loom.Dashboard.{Components, Live}
  @types ["workflow_gate_decided"]

  def load(access, run, params) do
    if Enum.any?(run.steps, &(&1.kind == :gate)) do
      with {:ok, page} <- page(access, run.workflow_id, params["approval_after"]),
           {:ok, selected} <- selected(access, run.workflow_id, params["decision"]) do
        {:ok, %{page: page, selected: selected}}
      end
    else
      {:ok, nil}
    end
  end

  defp events(access, id, cursor, limit),
    do:
      Loom.events(access.instance, access.context, id,
        after_sequence: cursor,
        limit: limit,
        types: @types
      )

  defp page(access, id, cursor) do
    case events(access, id, cursor, 8) do
      {:error, %{code: code, oldest_cursor: oldest}}
      when code in [:cursor_expired, :cursor_ahead] ->
        with {:ok, page} <- events(access, id, oldest, 8),
             do: {:ok, Map.put(page, :cursor_reset, true)}

      result ->
        result
    end
  end

  defp selected(_, _, ""), do: {:ok, nil}

  defp selected(access, id, value) do
    case Integer.parse(value) do
      {sequence, ""} when sequence > 0 and sequence <= 9_007_199_254_740_991 ->
        case events(access, id, sequence - 1, 1) do
          {:ok, %{events: [%{sequence: ^sequence} = event]}} -> {:ok, event}
          {:error, %{code: code} = error} when code in [:forbidden, :not_found] -> {:error, error}
          _ -> {:ok, :unavailable}
        end

      _ ->
        {:ok, :unavailable}
    end
  end

  def step(run, event) do
    gate_id = event.data["gate_id"]

    if is_binary(gate_id) and gate_id != "",
      do: Enum.find(run.steps, &(&1.kind == :gate and &1[:gate_id] == gate_id))
  end

  def evidence_links(run, selected) do
    for id <- selected.dependencies,
        dependency = Enum.find(run.steps, &(&1.id == id)),
        dependency && dependency.kind == :operation,
        attempt = List.last(dependency.attempts),
        attempt && attempt.status == :completed,
        do: %{step: id, attempt: attempt.attempt_id}
  end

  def outcome(%{data: %{"decision" => "approve"}}), do: "Approved"
  def outcome(%{data: %{"decision" => "reject"}}), do: "Rejected"
  def outcome(_), do: "Unknown"

  def decision_path(base, run, params, sequence),
    do:
      Live.run_path(
        base,
        run.workflow_id,
        Map.put(
          Loom.Dashboard.RunNavigation.keep(params, ["step", "attempt", "approval_after"])
          |> Map.put("tab", "decisions"),
          "decision",
          sequence
        )
      ) <> "#approval-record"

  def consequence(:approve),
    do:
      "Approves this candidate at this gate. Downstream steps may then become eligible; their execution and results still need to be checked."

  def consequence(:reject),
    do:
      "Rejects this workflow and stops further admission. Work already dispatched may still need outcome review."

  attr(:run, :map, required: true)
  attr(:step, :map, required: true)

  def target(assigns) do
    downstream =
      for step <- assigns.run.steps,
          assigns.step.id in Map.get(step, :dependencies, []),
          do: step.id

    assigns = assign(assigns, :downstream, downstream)

    ~H"""
    <section id="decision-target" class="loom-decision-target">
      <h3>Decision for {@step.id}</h3>
      <dl class="loom-decision-scope">
        <dt>Policy</dt><dd>{@step.gate.policy} · version {@step.gate.policy_version}</dd>
        <dt>Candidate from</dt><dd>
          {if @step.dependencies == [],
            do: "No upstream steps",
            else: Enum.join(@step.dependencies, ", ")}
        </dd>
        <dt>Directly downstream</dt><dd>
          {if @downstream == [], do: "No downstream steps", else: Enum.join(@downstream, ", ")}
        </dd>
      </dl>
      <div class="loom-decision-consequences">
        <div>
          <h4>If approved</h4><p>{consequence(:approve)}</p>
        </div>
        <div>
          <h4>If rejected</h4><p>{consequence(:reject)}</p>
        </div>
      </div>
      <p class="loom-muted">
        The command binds this candidate, policy evidence and run revision. A changed run requires a fresh review.
      </p>
    </section>
    """
  end

  attr(:state, :map, required: true)
  attr(:run, :map, required: true)
  attr(:base, :string, required: true)
  attr(:params, :map, required: true)

  def panel(assigns) do
    ~H"""
    <section id="approval-history" class="loom-panel loom-approvals">
      <details
        id={"approval-history-#{@run.workflow_id}"}
        open={@params["decision"] != ""}
        phx-mounted={JS.ignore_attributes("open")}
      >
        <summary>Approval history</summary>
        <div class="loom-approvals-body">
          <p class="loom-muted">Recorded host decisions for this run, ordered oldest first.</p>
          <p :if={@state.page.event_history.truncated} id="approval-retention" role="status">
            Earlier events have expired. This history may be incomplete.
          </p>
          <p :if={@state.page[:cursor_reset]} role="status">
            The saved history position is unavailable. Showing retained decisions.
          </p>
          <p :if={@state.page.events == []} id="approval-empty">
            No retained approval decisions on this page.
          </p>
          <ul class="loom-approval-list">
            <li :for={event <- @state.page.events} id={"approval-#{event.sequence}"}>
              <div>
                <.link
                  patch={decision_path(@base, @run, @params, event.sequence)}
                  aria-current={
                    if @params["decision"] == to_string(event.sequence), do: "true", else: "false"
                  }
                >
                  {outcome(event)} · {if step(@run, event),
                    do: step(@run, event).id,
                    else: "Approval gate"}
                </.link>
                <span>{event.data["actor_id"] || "Unknown actor"}</span>
              </div>
              <time datetime={Components.iso(event.at_unix_ms)}>{Components.timestamp(
                event.at_unix_ms
              )}</time>
            </li>
          </ul>
          <nav
            :if={@params["approval_after"] > 0 or @state.page.has_more}
            class="loom-pagination"
            aria-label="Approval history pages"
          >
            <.link
              :if={@params["approval_after"] > 0}
              class="loom-button"
              patch={
                Live.run_path(
                  @base,
                  @run.workflow_id,
                  Loom.Dashboard.RunNavigation.keep(@params, ["step", "attempt"])
                )
              }
            >First decisions</.link>
            <.link
              :if={@state.page.has_more}
              class="loom-button"
              patch={
                Live.run_path(
                  @base,
                  @run.workflow_id,
                  Map.put(
                    Loom.Dashboard.RunNavigation.keep(@params, ["step", "attempt"]),
                    "approval_after",
                    @state.page.next_cursor
                  )
                )
              }
            >Next decisions →</.link>
          </nav>
          <p :if={@state.selected == :unavailable} id="approval-unavailable" role="status">
            This approval record is unavailable. It may have expired or the bookmark may not identify an approval decision.
          </p>
          <.record
            :if={is_map(@state.selected)}
            event={@state.selected}
            run={@run}
            base={@base}
            params={@params}
          />
        </div>
      </details>
    </section>
    """
  end

  attr(:event, :map, required: true)
  attr(:run, :map, required: true)
  attr(:base, :string, required: true)
  attr(:params, :map, required: true)

  def record(assigns) do
    assigns = assign(assigns, :gate_step, step(assigns.run, assigns.event))

    ~H"""
    <section id="approval-record" class="loom-approval-record" aria-labelledby="approval-record-title">
      <h3 id="approval-record-title">{outcome(@event)} · decision #{@event.sequence}</h3>
      <p class="loom-muted">
        Historical record. Current step results may differ from the evidence reviewed at this decision.
      </p>
      <p :if={@event.data["decision"] == "approve"}>
        This decision approved the recorded candidate at this gate. It does not establish the outcome of downstream work.
      </p>
      <p :if={@event.data["decision"] == "reject"}>
        This decision rejected the workflow. Review execution for the outcome of any work already dispatched.
      </p>
      <dl>
        <dt>Actor</dt><dd>{@event.data["actor_id"] || "Unknown"}</dd>
        <dt>Recorded at</dt><dd>{Components.timestamp(@event.at_unix_ms)}</dd>
        <dt>Policy version</dt><dd>{@event.data["policy_version"] || "Unknown"}</dd>
        <dt>Reviewed revision</dt><dd>{@event.data["expected_revision"] || "Unknown"}</dd>
        <dt>Candidate fingerprint</dt><dd>{@event.data["candidate_digest"] || "Unknown"}</dd>
        <dt>Evidence fingerprint</dt><dd>{@event.data["evidence_digest"] || "Unknown"}</dd>
        <dt>Command</dt><dd>{@event.data["command_id"] || "Unknown"}</dd>
      </dl>
      <.link
        :if={@gate_step}
        class="loom-button"
        patch={
          Live.run_path(
            @base,
            @run.workflow_id,
            Map.merge(Loom.Dashboard.RunNavigation.keep(@params, ["decision", "approval_after"]), %{
              "tab" => "decisions",
              "step" => @gate_step.id
            })
          ) <> "#approval-review"
        }
      >View current gate</.link>
      <.link
        class="loom-button"
        patch={
          Live.run_path(
            @base,
            @run.workflow_id,
            Map.merge(Loom.Dashboard.RunNavigation.keep(@params, ["step", "attempt"]), %{
              "tab" => "execution",
              "history" => "1",
              "event_after" => @event.sequence - 1
            })
          ) <> "#event-#{@event.sequence}"
        }
      >View event context</.link>
    </section>
    """
  end
end
