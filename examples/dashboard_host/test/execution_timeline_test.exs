defmodule DashboardHost.ExecutionTimelineTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  defp fixture do
    {:ok, %{workflow_id: id}} =
      DashboardHost.Demo.submit("Timing #{System.unique_integer([:positive])}")

    {:ok, run} =
      Loom.Testing.await_status(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        id,
        :waiting_for_approval
      )

    run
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

  test "malformed presentation falls back and revoked reads clear timeline evidence" do
    run = fixture()

    {:ok, view, _} =
      live(
        build_conn(),
        "/loom/runs/#{run.workflow_id}?execution_view[bad]=x&timeline_zoom=900&timeline_page=-1"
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
