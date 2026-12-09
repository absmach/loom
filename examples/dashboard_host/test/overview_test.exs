# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.OverviewTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  test "overview reads real cohorts and an independent all-dates attention inbox" do
    {:ok, access} = DashboardHost.Access.resolve_target(%{"demo_user" => "operator"}, "sandbox")
    id = "overview-#{System.unique_integer([:positive])}"
    command = Loom.Workflow.submission(Loom.Testing.fixture(), id, id, %{"mode" => "wait"})
    {:ok, %{workflow_id: id}} = Loom.submit(access.instance, access.context, command)

    {:ok, _} =
      Loom.Testing.await_status(access.instance, access.context, id, :waiting_for_approval)

    {:ok, view, _} =
      live(
        build_conn(),
        "/loom/overview?workspace=sandbox&from=2000-01-01T00:00:00&to=2000-01-02T00:00:00&issue_kind=budget_blocked&q=ignored&batch=ignored"
      )

    assert has_element?(view, "#overview-nav[aria-current='page']")
    assert has_element?(view, "#overview-stats", "Runs created")
    assert has_element?(view, "#overview-recent", "No runs in this range")
    assert has_element?(view, "a.loom-overview-issue[href*='#{id}'][href*='tab=decisions']")
    assert has_element?(view, "#overview-inbox[href='/loom/attention?workspace=sandbox']")
    state = :sys.get_state(view.pid).socket.assigns
    assert state.aggregate.total == 0
    assert state.attention.total_issues > 0
    assert state.params["q"] == ""
    assert state.params["batch"] in [nil, ""]
    refute has_element?(view, "#bulk-controls")
    refute has_element?(view, "#capacity-control")
  end

  test "invalid cohort leaves attention available and provides recovery navigation" do
    {:ok, view, _} = live(build_conn(), "/loom/overview?from=invalid&to=invalid")
    assert has_element?(view, "#overview-page [role='status']", "Run totals are unavailable")
    refute has_element?(view, "#overview-stats")
    assert has_element?(view, "#overview-inbox")
    assert has_element?(view, "#overview-recent", "Recent runs unavailable")
  end

  test "workspace changes stay on overview and revocation clears data" do
    {:ok, view, _} = live(build_conn(), "/loom/overview?workspace=studio")
    render_change(view, "switch_workspace", %{"workspace" => "review"})
    assert_patch(view, "/loom/overview?workspace=review")
    assert has_element?(view, "#overview-nav[aria-current='page']")
    assert has_element?(view, "#overview-inbox[href$='workspace=review']")
    Application.put_env(:dashboard_host, :hidden_workspaces, ["review"])
    on_exit(fn -> Application.delete_env(:dashboard_host, :hidden_workspaces) end)
    send(view.pid, :refresh)
    assert has_element?(view, ".loom-error")
    refute has_element?(view, "#overview-page")
    assert :sys.get_state(view.pid).socket.assigns.aggregate == nil
    assert :sys.get_state(view.pid).socket.assigns.attention == nil
  end

  test "resource navigation selects the corresponding page and preserves workspace" do
    for {nav, tab} <- [
          {"execution", "workers"},
          {"sandboxes", "sandboxes"},
          {"capacity", "capacity"}
        ] do
      {:ok, view, _} = live(build_conn(), "/loom/execution?workspace=sandbox&resource_tab=#{tab}")
      assert has_element?(view, "##{nav}-nav[aria-current='page'][href*='workspace=sandbox']")
      refute has_element?(view, "#execution-tabs")
    end

    {:ok, usage, _} = live(build_conn(), "/loom?view=usage&workspace=review")
    assert has_element?(usage, "#usage-nav[aria-current='page']")
    refute has_element?(usage, ".loom-nav-item[aria-label='Runs'][aria-current]")
  end
end
