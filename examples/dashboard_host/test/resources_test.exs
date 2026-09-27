defmodule DashboardHost.ResourcesTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  test "registry links exact templates and scopes remain distinct" do
    {:ok, %{workflow_id: id}} =
      DashboardHost.Demo.submit("Product brief · Studio", "wait", 0, :suspend)

    {:ok, _} =
      Loom.Testing.await_status(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        id,
        :waiting_for_approval
      )

    {:ok, view, _} = live(build_conn(), "/loom/workflows?workspace=studio")
    assert has_element?(view, "#workflows-page")
    assert has_element?(view, "#service-identity", "Environment: Demo")
    assert has_element?(view, ".loom-registry-entry a[href='/loom/runs/#{id}?workspace=studio']")
    assert has_element?(view, ".loom-resource-schema", "Definition identity")
    refute has_element?(view, "#run-filters")
    render_patch(view, "/loom/workflows?workspace=review")
    assert has_element?(view, "#workflows-empty")
    refute has_element?(view, ".loom-registry-entry")
    render_patch(view, "/loom/workflows?workspace=sandbox")
    assert has_element?(view, "#resources-status", "not configured")
    refute has_element?(view, "#service-identity")
    render_patch(view, "/loom/workflows?workspace=unknown")
    assert has_element?(view, ".loom-error")
    refute has_element?(view, "#workflows-page")
  end

  test "registry revocation removes visible definitions on refresh and reconnect" do
    {:ok, view, _} = live(build_conn(), "/loom/workflows")
    assert has_element?(view, ".loom-registry-entry")
    Application.put_env(:dashboard_host, :allow_resources, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_resources) end)
    send(view.pid, :refresh)
    assert render(view) =~ "not shared by host policy"
    refute has_element?(view, ".loom-registry-entry")
    {:ok, reopened, _} = live(build_conn(), "/loom/workflows")
    refute has_element?(reopened, "#service-identity")
  end

  test "workers and sandboxes remain independent of instance capacity controls" do
    {:ok, view, _} = live(build_conn(), "/loom/execution?workspace=studio&q=no-such-run")
    assert has_element?(view, "#execution-tab-workers[aria-current='page']")
    assert has_element?(view, "[data-executor='demo-healthy']", "Connected")
    assert has_element?(view, "[data-executor='demo-healthy']", "fixture.draft")
    assert has_element?(view, "[data-executor='demo-stale']", "Unknown")
    refute has_element?(view, "#capacity-control")
    view |> element("#execution-tab-sandboxes") |> render_click()
    assert has_element?(view, "#sandboxes-empty", "No authorized sandbox mappings")
    refute has_element?(view, "#executor-inventory")
    view |> element("#execution-tab-capacity") |> render_click()
    assert has_element?(view, "#capacity-control")
    assert has_element?(view, "#execution-cohort-total strong", "0")
    assert :sys.get_state(view.pid).socket.assigns.params["workspace"] == "studio"
    assert :sys.get_state(view.pid).socket.assigns.params["q"] == "no-such-run"
    refute has_element?(view, "#sandbox-observations")
    view |> element("#execution-back-runs") |> render_click()
    assert has_element?(view, "#runs-view-all[aria-current='page']")
    refute has_element?(view, "#capacity-control")
  end
end
