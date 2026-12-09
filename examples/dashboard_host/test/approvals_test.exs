# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.ApprovalsTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  defp context, do: DashboardHost.Demo.context()
  defp path(id), do: "/loom/runs/#{id}"

  defp ready(id),
    do: Loom.Testing.await_status(DashboardHost.Loom, context(), id, :waiting_for_approval)

  defp submit do
    {:ok, %{workflow_id: id}} = DashboardHost.Demo.submit("Approval navigation")
    {:ok, run} = ready(id)
    {id, run}
  end

  defp decide(run, gate, outcome, command_id \\ "approval-navigation") do
    {:ok, command} = Loom.Workflow.decision(run, gate, command_id, outcome, "fixture")
    command = %{command | receipt_ref: DashboardHost.Policy.receipt(context(), command)}
    {:ok, _} = Loom.decide_gate(DashboardHost.Loom, context(), command)
    command
  end

  defp refresh(view) do
    send(view.pid, :refresh)
    render(view)
  end

  setup do
    on_exit(fn ->
      for flag <- [:allow_reads, :allow_actions],
          do: Application.delete_env(:dashboard_host, flag)
    end)

    :ok
  end

  test "waiting approval links to exact recorded candidate evaluation without acting" do
    {id, run} = submit()
    review = Enum.find(run.steps, &(&1.id == "review"))
    attempt = List.last(review.attempts).attempt_id
    {:ok, view, _} = live(build_conn(), path(id))
    assert has_element?(view, "#approval-empty")
    view |> element("#candidate-evidence-links a") |> render_click()
    assert_patch(view, path(id) <> "?attempt=#{attempt}&pane=graph&step=review&tab=output")
    assert has_element?(view, "#attempt-inspection", "Recorded review")
    assert has_element?(view, "#attempt-inspection [data-status='unknown']", "Editorial quality")
    assert {:ok, after_read} = Loom.get(DashboardHost.Loom, context(), id)
    assert after_read.revision == run.revision
    assert after_read.status == :waiting_for_approval
  end

  test "approve and reject records bookmark exact evidence and remain passive" do
    for {outcome, status, label} <- [
          {:approve, :completed, "Approved"},
          {:reject, :rejected, "Rejected"}
        ] do
      {id, run} = submit()
      command = decide(run, "accept", outcome)
      {:ok, done} = Loom.Testing.await_status(DashboardHost.Loom, context(), id, status)

      {:ok, %{events: [event]}} =
        Loom.events(DashboardHost.Loom, context(), id, types: ["workflow_gate_decided"])

      {:ok, view, _} = live(build_conn(), path(id))
      assert has_element?(view, "#approval-#{event.sequence}", "#{label} · accept")
      view |> element("#approval-#{event.sequence} a") |> render_click()
      url = assert_patch(view)
      query = URI.decode_query(URI.parse(url).query)
      assert query["decision"] == to_string(event.sequence)
      assert query["tab"] == "decisions"
      assert has_element?(view, "#approval-record", command.candidate_digest)
      assert has_element?(view, "#approval-record", command.evidence_digest)
      assert has_element?(view, "#approval-record", "demo-operator")
      refresh(view)
      Application.put_env(:dashboard_host, :allow_actions, false)
      {:ok, reopened, _} = live(build_conn(), url)
      assert has_element?(reopened, "#approval-record", label)
      refute has_element?(reopened, "#action-confirm")
      render_change(reopened, "filter_activity", %{"activity" => %{"q" => "", "level" => ""}})
      render_change(reopened, "filter_logs", %{"logs" => %{"q" => ""}})
      refute_patched(reopened)
      reopened |> element("#approval-record a", "View current gate") |> render_click()
      assert has_element?(reopened, "#workflow-graph [data-step='accept'][aria-current='step']")
      assert has_element?(reopened, "#approval-record", "Historical record")
      reopened |> element("#approval-record a", "View event context") |> render_click()
      assert has_element?(reopened, "#event-#{event.sequence}")
      refute has_element?(reopened, "#approval-record")
      reopened |> element("#event-#{event.sequence} a", "View approval record") |> render_click()
      assert has_element?(reopened, "#approval-record", label)
      {:ok, after_read} = Loom.get(DashboardHost.Loom, context(), id)
      assert after_read.revision == done.revision

      assert {:ok, %{events: [^event]}} =
               Loom.events(DashboardHost.Loom, context(), id, types: ["workflow_gate_decided"])

      Application.delete_env(:dashboard_host, :allow_actions)
    end
  end

  test "invalid bookmarks do not fall forward to another event" do
    {id, run} = submit()
    decide(run, "accept", :approve)
    {:ok, _} = Loom.Testing.await_status(DashboardHost.Loom, context(), id, :completed)

    for value <- [
          "1",
          "999999",
          "-1",
          "invalid",
          "9007199254740992",
          String.duplicate("0", 62) <> "11invalid"
        ] do
      {:ok, view, _} = live(build_conn(), path(id) <> "?decision=#{value}")
      assert has_element?(view, "#approval-unavailable")
      refute has_element?(view, "#approval-record")
    end
  end

  test "history paginates decisions across intervening events and bookmarks later pages" do
    fixture = Loom.Testing.fixture()
    definition = %{fixture | steps: Enum.reject(fixture.steps, &(&1.kind == :gate))}

    definition =
      Enum.reduce(1..9, definition, fn n, d ->
        Loom.Workflow.gate(d, "gate-#{n}", "host-acceptance-v1",
          dependencies: [if(n == 1, do: "review", else: "gate-#{n - 1}")]
        )
      end)

    definition = put_in(definition.limits.max_steps, 16)

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        DashboardHost.Loom,
        context(),
        Loom.Workflow.submission(definition, "multi-gate", "multi-gate", %{})
      )

    for n <- 1..9 do
      {:ok, run} = ready(id)
      decide(run, "gate-#{n}", :approve, "approve-#{n}")
    end

    {:ok, _} = Loom.Testing.await_status(DashboardHost.Loom, context(), id, :completed)

    {:ok, %{events: events}} =
      Loom.events(DashboardHost.Loom, context(), id, types: ["workflow_gate_decided"])

    assert length(events) == 9
    {:ok, view, _} = live(build_conn(), path(id))

    for event <- Enum.take(events, 8),
        do: assert(has_element?(view, "#approval-#{event.sequence}"))

    refute has_element?(view, "#approval-#{List.last(events).sequence}")

    view |> element("#approval-history a", "Next decisions") |> render_click()
    assert has_element?(view, "#approval-history", "Approved · gate-9")
    refute has_element?(view, "#approval-#{hd(events).sequence}")
    last = List.last(events)
    view |> element("#approval-#{last.sequence} a") |> render_click()
    assert has_element?(view, "#approval-record", "decision ##{last.sequence}")
    view |> element("#approval-history a", "First decisions") |> render_click()
    assert has_element?(view, "#approval-#{hd(events).sequence}")
    refute has_element?(view, "#approval-record")
  end

  test "revocation and workspace changes remove previously loaded decision evidence" do
    {id, run} = submit()
    decide(run, "accept", :approve)
    {:ok, _} = Loom.Testing.await_status(DashboardHost.Loom, context(), id, :completed)

    {:ok, %{events: [event]}} =
      Loom.events(DashboardHost.Loom, context(), id, types: ["workflow_gate_decided"])

    url = path(id) <> "?decision=#{event.sequence}&tab=decisions"
    {:ok, view, _} = live(build_conn(), url)
    Application.put_env(:dashboard_host, :allow_reads, false)
    refresh(view)
    refute has_element?(view, "#approval-history")
    Application.delete_env(:dashboard_host, :allow_reads)
    {:ok, view, _} = live(build_conn(), url)
    render_patch(view, url <> "&workspace=review")
    refute has_element?(view, "#approval-record")
    refute render(view) =~ event.data["candidate_digest"]
  end

  @tag :retention
  test "expired decision bookmarks are unavailable while current gate status remains readable" do
    definition =
      Loom.Testing.fixture()
      |> Loom.Workflow.operation("after-approval", "fixture.draft", "1", dependencies: ["accept"])

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        DashboardHost.Loom,
        context(),
        Loom.Workflow.submission(definition, "expired-approval", "expired-approval", %{})
      )

    {:ok, run} = ready(id)
    decide(run, "accept", :approve)
    {:ok, done} = Loom.Testing.await_status(DashboardHost.Loom, context(), id, :completed)
    assert done.event_history.truncated
    decision_sequence = run.revision + 1
    assert done.event_history.first_available_sequence > decision_sequence
    {:ok, view, _} = live(build_conn(), path(id) <> "?decision=#{decision_sequence}")
    assert has_element?(view, "#approval-retention")
    assert has_element?(view, "#approval-unavailable")
    refute has_element?(view, "#approval-record")
    render_patch(view, path(id) <> "?approval_after=999999")
    assert has_element?(view, "#approval-history", "saved history position is unavailable")
  end
end
