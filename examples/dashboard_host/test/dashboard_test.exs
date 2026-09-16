defmodule DashboardHostTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  defp submit(title, mode \\ "wait", delay \\ 0) do
    {:ok, %{workflow_id: id}} = DashboardHost.Demo.submit(title, mode, delay)
    id
  end

  defp ready(id),
    do:
      Loom.Testing.await_status(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        id,
        :waiting_for_approval
      )

  defp path(id), do: "/loom/runs/" <> id

  test "filtered pages are scoped, bookmarkable and handle empty or malformed input" do
    title = "FindMe-#{System.unique_integer([:positive])}"
    id = submit(title)
    {:ok, _} = ready(id)
    submit("Unrelated document")
    {:ok, view, html} = live(build_conn(), "/loom?q=#{title}&status=waiting_for_approval")
    assert html =~ title
    refute has_element?(view, "#runs-table", "Unrelated document")
    assert has_element?(view, "#run-#{id}")
    view |> form("#run-filters", filters: %{q: "none-xyz", status: "failed"}) |> render_change()
    assert_patch(view, "/loom?q=none-xyz&status=failed")
    assert has_element?(view, ".loom-empty", "No runs found")
    {:ok, _, _} = live(build_conn(), "/loom?q[x]=bad&status=bogus&event_after[x]=bad")
  end

  test "graph step selection, attempts, candidate evidence and event pagination" do
    id = submit("Inspect this run")
    {:ok, _} = ready(id)
    {:ok, view, _} = live(build_conn(), path(id))
    assert has_element?(view, "#workflow-graph [data-step='accept'][aria-current='step']")
    assert has_element?(view, "#step-inspector", "Host approval")
    assert has_element?(view, "#step-inspector", "Evidence digest")
    view |> element("[data-step='draft']") |> render_click()
    assert_patch(view, path(id) <> "?step=draft")
    assert has_element?(view, "#step-inspector", "Attempt 1")
    assert has_element?(view, "#step-inspector", "draft-v1")
    assert has_element?(view, "#event-history #event-1")
    # Complete from the host, then inspect a page after the initial events.
    {:ok, snapshot} = ready(id)

    {:ok, decision} =
      Loom.Workflow.decision(snapshot, "accept", "approve", :approve, "fixture-receipt")

    {:ok, _} = Loom.decide_gate(DashboardHost.Loom, DashboardHost.Demo.context(), decision)

    {:ok, _} =
      Loom.Testing.await_status(DashboardHost.Loom, DashboardHost.Demo.context(), id, :completed)

    render_patch(view, path(id) <> "?event_after=10&step=draft")
    refute has_element?(view, "#event-1")
    assert has_element?(view, "#event-history", "Completed")
  end

  test "closing a LiveView stops its subscription and leaves the workflow alive; reconnect catches up" do
    id = submit("Survives disconnect", "wait", 250)
    {:ok, view, _} = live(build_conn(), path(id))
    GenServer.stop(view.pid, :normal)
    {:ok, _} = ready(id)
    {:ok, reconnected, _} = live(build_conn(), path(id))
    assert has_element?(reconnected, "#step-inspector", "Host approval")
    assert has_element?(reconnected, "#event-history #event-1")
  end

  test "revocation removes rendered data and a forged actor or tenant URL does not change scope" do
    title = "Private-title-#{System.unique_integer([:positive])}"
    id = submit(title)
    {:ok, _} = ready(id)
    {:ok, view, _} = live(build_conn(), path(id) <> "?tenant=other&actor=admin")
    assert render(view) =~ title
    Application.put_env(:dashboard_host, :allow_reads, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_reads) end)
    send(view.pid, :refresh)
    html = render(view)
    assert html =~ "access has expired"
    refute html =~ title
    refute html =~ "draft-v1"
    assert has_element?(view, "[role='alert']")
    refute has_element?(view, "#workflow-graph")
  end

  test "mount rechecks host session and missing runs reveal no data" do
    conn = build_conn() |> init_test_session(%{"demo_user" => "intruder"})
    {:ok, denied, _} = live(conn, "/loom")
    assert has_element?(denied, "[role='alert']", "not authorized")
    {:ok, missing, _} = live(build_conn(), "/loom/runs/unknown")
    assert has_element?(missing, "[role='alert']", "current scope")
  end

  test "compiled package assets are served by the host and contain no global reset" do
    css = get(build_conn(), "/loom-assets/v1/dashboard.css") |> response(200)
    assert css =~ ".loom-dashboard"
    refute css =~ "html{"
    js = get(build_conn(), "/assets/app.js") |> response(200)
    assert js =~ "LoomGraph"

    assert get(build_conn(), "/loom-assets/v1/hooks.js") |> response(200) =~
             "export const LoomGraph"
  end

  test "results are escaped and a failed operation exposes a bounded reason" do
    title = "<script>alert('test')</script>"
    id = submit(title, "fail")

    {:ok, _} =
      Loom.Testing.await_status(DashboardHost.Loom, DashboardHost.Demo.context(), id, :failed)

    {:ok, view, html} = live(build_conn(), path(id) <> "?step=draft")
    refute html =~ "<script>alert"
    assert has_element?(view, "#step-inspector", "missing a required section")
  end
end
