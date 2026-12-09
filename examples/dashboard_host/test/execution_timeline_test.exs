# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.ExecutionTimelineTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint
  require Record

  Record.defrecordp(
    :execution,
    Record.extract(:execution,
      from: Path.expand("../../../apps/loom_store/include/loom_store.hrl", __DIR__)
    )
  )

  defp fixture(mode \\ "wait") do
    {:ok, %{workflow_id: id}} =
      DashboardHost.Demo.submit("Timing #{System.unique_integer([:positive])}", mode)

    {:ok, run} =
      Loom.Testing.await_status(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        id,
        :waiting_for_approval
      )

    run
  end

  test "instrumented model/tool spans stay bound to the selected attempt" do
    run = fixture("spans")
    draft = Enum.find(run.steps, &(&1.id == "draft"))
    attempt = List.last(draft.attempts).attempt_id

    {:ok, page} =
      Loom.spans(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        run.workflow_id,
        "draft",
        attempt
      )

    assert page.total_spans == 4
    [model, tool, _, open] = page.spans
    assert tool.parent_span_id == model.span_id
    assert open.finished_at_unix_ms == :null

    {:ok, view, _} =
      live(
        build_conn(),
        "/loom/runs/#{run.workflow_id}?execution_view=timeline&step=draft&attempt=#{attempt}"
      )

    assert has_element?(view, "[data-span-record='#{tool.span_id}']")
    assert has_element?(view, "[data-span-record='#{open.span_id}']", "End not reported")
    view |> element("[data-timing-span='#{tool.span_id}']") |> render_click()
    assert has_element?(view, "[data-timing-span='#{tool.span_id}'][aria-current='true']")
    assert has_element?(view, "#selected-span-evidence", tool.name)

    for tab <- ~w(logs execution) do
      view |> element("#run-tab-#{tab}") |> render_click()
      assert :sys.get_state(view.pid).socket.assigns.params["span"] == tool.span_id
    end

    view
    |> element("[data-timing-attempt='#{attempt}']:not([data-timing-span])")
    |> render_click()

    refute has_element?(view, "#selected-span-evidence")
    view |> element("#execution-view-graph") |> render_click()
    view |> element(".loom-node[data-step='review']") |> render_click()
    view |> element("#execution-view-timeline") |> render_click()
    refute has_element?(view, "[data-span-record]")
  end

  test "timeline opens exact attempts and preserves view, zoom, and target across tabs and reload" do
    run = fixture()
    step = Enum.find(run.steps, &(&1.kind == :operation))
    attempt = List.last(step.attempts)
    {:ok, view, _} = live(build_conn(), "/loom/runs/#{run.workflow_id}")
    refute has_element?(view, "#execution-timeline")
    assert has_element?(view, "#workflow-graph:not([hidden])")
    view |> element("#execution-view-timeline") |> render_click()
    assert has_element?(view, "#execution-timeline")
    assert has_element?(view, "#workflow-graph[hidden]")
    view |> element("[data-timing-attempt='#{attempt.attempt_id}']") |> render_click()
    assert has_element?(view, "#step-inspector-title", step.id)
    assert :sys.get_state(view.pid).socket.assigns.evidence.attempt_id == attempt.attempt_id
    view |> element("nav[aria-label='Timeline zoom'] a", "4×") |> render_click()

    for tab <- ~w(logs output decisions usage execution) do
      view |> element("#run-tab-#{tab}") |> render_click()
      params = :sys.get_state(view.pid).socket.assigns.params
      assert params["execution_view"] == "timeline"
      assert params["timeline_zoom"] == "4"
      assert params["attempt"] == attempt.attempt_id
    end

    send(view.pid, :refresh)
    assert render(view) =~ "execution-timeline"
    view |> element("#execution-view-graph") |> render_click()
    assert has_element?(view, "#workflow-graph:not([hidden])")
    assert :sys.get_state(view.pid).socket.assigns.evidence.attempt_id == attempt.attempt_id
  end

  test "graph step selection remains a step selection when switching to timeline" do
    run = fixture()
    {:ok, view, _} = live(build_conn(), "/loom/runs/#{run.workflow_id}")

    for step <- run.steps do
      view |> element("#workflow-graph [data-step='#{step.id}']") |> render_click()
      view |> element("#execution-view-timeline") |> render_click()
      assert has_element?(view, "summary[data-timing-step='#{step.id}'][aria-current='true']")
      refute has_element?(view, ".loom-timing-detail [aria-current='true']")
      view |> element("#execution-view-graph") |> render_click()
      assert has_element?(view, ".loom-node[data-step='#{step.id}'][aria-current='step']")
    end
  end

  test "approval wait boundaries render and open the same gate inspector" do
    for {outcome, status, label} <- [
          {:approve, :completed, "Approved"},
          {:reject, :rejected, "Rejected"},
          {:cancel, :cancelled, "Cancelled"}
        ] do
      run = fixture()
      context = DashboardHost.Demo.context()
      {:ok, view, _} = live(build_conn(), "/loom/runs/#{run.workflow_id}?execution_view=timeline")

      assert has_element?(
               view,
               ".loom-timing-detail .loom-timing-label",
               "Waiting for approval · end not recorded"
             )

      refute has_element?(view, ".loom-timing-span.is-approval")

      view
      |> element("[data-timing-step='accept'][data-timing-wait]", "Approval wait")
      |> render_click()

      assert has_element?(view, "#step-inspector-title", "accept")
      assert :sys.get_state(view.pid).socket.assigns.params["attempt"] == ""

      if outcome == :cancel do
        {:ok, _} =
          Loom.cancel(
            DashboardHost.Loom,
            context,
            Loom.Workflow.cancellation(run, "timing-cancel", "Timing test")
          )
      else
        {:ok, command} =
          Loom.Workflow.decision(run, "accept", "timing-decide", outcome, "fixture")

        command = %{command | receipt_ref: DashboardHost.Policy.receipt(context, command)}
        {:ok, _} = Loom.decide_gate(DashboardHost.Loom, context, command)
      end

      {:ok, _} = Loom.Testing.await_status(DashboardHost.Loom, context, run.workflow_id, status)
      send(view.pid, :refresh)
      render(view)
      assert has_element?(view, ".loom-timing-span.is-approval")
      assert has_element?(view, ".loom-timing-detail .loom-timing-label", label)

      assert has_element?(
               view,
               "[data-timing-step='accept'][data-timing-wait] small",
               "wait"
             )

      view |> element("#run-tab-decisions") |> render_click()
      view |> element("#run-tab-execution") |> render_click()
      assert has_element?(view, ".loom-timing-span.is-approval")
    end
  end

  test "grouped attempts retain exact selection and expose retained step waits" do
    run = fixture()
    {:ok, view, _} = live(build_conn(), "/loom/runs/#{run.workflow_id}?execution_view=timeline")
    assert length(:sys.get_state(view.pid).socket.assigns.timeline.rows) == 5
    attempt = List.last(Enum.find(run.steps, &(&1.id == "review")).attempts)
    assert has_element?(view, "[data-timing-group]")
    assert has_element?(view, "#execution-timeline .is-dependency")
    assert has_element?(view, "[data-timing-step='review'][data-timing-wait]")

    wait_row =
      Enum.find(
        :sys.get_state(view.pid).socket.assigns.timeline.rows,
        &(&1.step == "review" and is_map(&1[:wait]))
      )

    assert wait_row.wait.attempt_id == attempt.attempt_id
    view |> element("[data-timing-wait='#{wait_row.wait.wait_id}']") |> render_click()
    assert :sys.get_state(view.pid).socket.assigns.params["wait"] == wait_row.wait.wait_id

    assert has_element?(
             view,
             "#step-inspector [data-wait-id='#{wait_row.wait.wait_id}'].loom-selected-wait"
           )

    assert has_element?(view, "#execution-evidence .loom-attempt-list")
    refute has_element?(view, "#attempt-evidence")
    refute has_element?(view, "#execution-evidence .is-selected")
    assert has_element?(view, "#step-wait-timing .loom-attempt-link.is-selected")
    assert has_element?(view, "#step-wait-timing a", attempt.attempt_id)
    view |> element("#run-tab-logs") |> render_click()
    view |> element("#run-tab-execution") |> render_click()
    assert :sys.get_state(view.pid).socket.assigns.params["wait"] == wait_row.wait.wait_id
    view |> element("[data-timing-attempt='#{attempt.attempt_id}']") |> render_click()
    assert has_element?(view, "#step-inspector-title", "review")

    assert has_element?(
             view,
             "#step-inspector [data-step-wait='dependency']",
             "Dependencies released"
           )

    for tab <- ~w(logs output decisions usage execution) do
      view |> element("#run-tab-#{tab}") |> render_click()
      assert :sys.get_state(view.pid).socket.assigns.params["attempt"] == attempt.attempt_id
    end

    send(view.pid, :refresh)
    render(view)
    params = :sys.get_state(view.pid).socket.assigns.params

    {:ok, reloaded, _} =
      live(build_conn(), Loom.Dashboard.Live.run_path("/loom", run.workflow_id, params))

    assert has_element?(
             reloaded,
             "#step-inspector [data-step-wait='dependency']",
             "Dependencies released"
           )

    assert :sys.get_state(reloaded.pid).socket.assigns.evidence.attempt_id == attempt.attempt_id
  end

  test "retained history pages keep the exact target across reload and tabs" do
    # Persisted-history fixture only: production dashboard code still uses the SDK.
    run = fixture()
    id = run.workflow_id
    original = hd(hd(run.steps).attempts).attempt_id
    store = :loom_services.store(:loom_instance.options(DashboardHost.Loom))
    {:ok, recorded} = :loom_store.get(store, :executions, original)

    for n <- 2..44 do
      :ok =
        :loom_store.put(
          store,
          :executions,
          execution(recorded, id: "#{original}-history-#{n}", attempt: n)
        )
    end

    {:ok, view, _} = live(build_conn(), "/loom/runs/#{id}?execution_view=timeline")
    assert length(:sys.get_state(view.pid).socket.assigns.timeline.rows) == 40
    assert has_element?(view, "#execution-timeline details[open]")
    {:ok, snapshot} = Loom.get(DashboardHost.Loom, DashboardHost.Demo.context(), id)
    refute Enum.any?(hd(snapshot.steps).attempts, &(&1.attempt_id == original))
    assert has_element?(view, "[data-timing-attempt='#{original}']")
    view |> element("[data-timing-attempt='#{original}']") |> render_click()
    assert :sys.get_state(view.pid).socket.assigns.evidence.attempt_id == original
    assert has_element?(view, "#selected-older-attempt", "Inspecting retained attempt 1")
    assert has_element?(view, "#timeline-next")
    view |> element("#timeline-next") |> render_click()
    assert has_element?(view, ".loom-pagination", "Page 2 of 2")
    refute has_element?(view, "#timeline-next")
    [row | _] = :sys.get_state(view.pid).socket.assigns.timeline.rows
    view |> element("[data-timing-attempt='#{row.attempt.attempt_id}']") |> render_click()
    assert :sys.get_state(view.pid).socket.assigns.evidence.attempt_id == row.attempt.attempt_id
    cursor = :sys.get_state(view.pid).socket.assigns.params["timeline_cursor"]
    view |> element("#run-tab-logs") |> render_click()
    view |> element("#run-tab-execution") |> render_click()
    assert :sys.get_state(view.pid).socket.assigns.params["timeline_cursor"] == cursor
    assert has_element?(view, ".loom-pagination", "Page 2 of 2")

    url =
      "/loom/runs/#{id}?" <>
        URI.encode_query(%{
          "execution_view" => "timeline",
          "timeline_cursor" => cursor,
          "step" => row.step,
          "attempt" => row.attempt.attempt_id
        })

    {:ok, reloaded, _} = live(build_conn(), url)
    assert has_element?(reloaded, ".loom-pagination", "Page 2 of 2")

    assert :sys.get_state(reloaded.pid).socket.assigns.evidence.attempt_id ==
             row.attempt.attempt_id

    reloaded |> element("#timeline-previous") |> render_click()
    assert has_element?(reloaded, ".loom-pagination", "Page 1 of 2")

    assert :sys.get_state(reloaded.pid).socket.assigns.evidence.attempt_id ==
             row.attempt.attempt_id

    reloaded |> element("#timeline-next") |> render_click()
    :ok = :loom_store.delete(store, :executions, "#{original}-history-2")
    send(reloaded.pid, :refresh)
    render(reloaded)
    assert has_element?(reloaded, "#timeline-error", "Attempt history changed")
    refute has_element?(reloaded, "[data-timing-attempt]")
    reloaded |> element("#timeline-refresh") |> render_click()
    assert has_element?(reloaded, ".loom-pagination", "Page 1 of 2")
  end

  test "invalid history cursor shows a refresh action instead of partial snapshot rows" do
    run = fixture()

    {:ok, view, _} =
      live(
        build_conn(),
        "/loom/runs/#{run.workflow_id}?execution_view=timeline&timeline_cursor=bad"
      )

    assert has_element?(view, "#timeline-error")
    refute has_element?(view, "[data-timing-attempt]")
    view |> element("#timeline-refresh") |> render_click()
    refute has_element?(view, "#timeline-error")
    assert has_element?(view, "[data-timing-attempt]")
  end

  test "malformed presentation falls back and revoked reads clear timeline evidence" do
    run = fixture()

    {:ok, view, _} =
      live(
        build_conn(),
        "/loom/runs/#{run.workflow_id}?execution_view[bad]=x&timeline_zoom=900&timeline_cursor[bad]=x"
      )

    assert has_element?(view, "#workflow-graph:not([hidden])")
    view |> element("#execution-view-timeline") |> render_click()
    assert has_element?(view, "#execution-timeline")
    Application.put_env(:dashboard_host, :allow_reads, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_reads) end)
    send(view.pid, :refresh)
    render(view)
    assert has_element?(view, ".loom-error")
    refute has_element?(view, "#execution-timeline")
  end
end
