# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.ResourcesTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  test "configured application identity is displayed once and keeps workspace scope" do
    original = Application.fetch_env!(:dashboard_host, :service_identity)
    on_exit(fn -> Application.put_env(:dashboard_host, :service_identity, original) end)
    identity = %{application_name: "Support assistant", environment: "Staging"}
    Application.put_env(:dashboard_host, :service_identity, identity)

    context = DashboardHost.Demo.context()
    assert {:ok, catalog} = DashboardHost.ServiceResources.snapshot(context, %{})
    assert catalog.services == [Map.put(identity, :scope, context.scope)]
    assert {:ok, resources} = Loom.resources(DashboardHost.Loom, context)
    assert resources.services == [identity]

    {:ok, view, _} = live(build_conn(), "/loom/workflows?workspace=studio")
    assert has_element?(view, "#service-identity", "Application: Support assistant")
    assert has_element?(view, "#service-identity", "Environment: Staging")
    refute has_element?(view, ".loom-workflow-card header .loom-badge")
    assert has_element?(view, ".loom-workflow-card", "Product brief · Studio")

    render_patch(view, "/loom/workflows?workspace=review")
    refute has_element?(view, "#service-identity", "Support assistant")
    assert has_element?(view, "#workflows-empty")
  end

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

    assert view
           |> element("#workflow-library")
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query(".loom-workflow-card")
           |> Enum.count() == 6

    assert has_element?(view, ".loom-workflow-description", "Draft a product brief")
    assert has_element?(view, ".loom-workflow-card footer", "3 steps · 1 gate")
    assert has_element?(view, ".loom-workflow-activity", "Linked sample · last 24 hours")

    assert has_element?(
             view,
             "#service-identity",
             "Environment: " <>
               Application.fetch_env!(:dashboard_host, :service_identity).environment
           )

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

  test "sandbox cards preserve exact attempts and unknown state after freshness expires" do
    {:ok, %{workflow_id: id}} =
      DashboardHost.Demo.submit("Sandbox observation", "wait", 0, :suspend)

    context = DashboardHost.Demo.context()
    {:ok, run} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :waiting_for_approval)
    step = Enum.find(run.steps, &(&1.id == "draft"))
    attempt = hd(step.attempts)

    observation = %{
      scope: context.scope,
      provider: "test-provider",
      display_name: "Browser validation",
      region: "eu-west",
      cpu_millicores: 1250,
      memory_bytes: 268_435_456,
      sandbox_id: "observed-resource",
      workflow_id: id,
      step_id: step.id,
      attempt_id: attempt.attempt_id,
      state: :stopped,
      cleanup: :requested,
      observed_at_unix_ms: System.system_time(:millisecond)
    }

    Application.put_env(:dashboard_host, :sandbox_observations, [observation])
    on_exit(fn -> Application.delete_env(:dashboard_host, :sandbox_observations) end)
    {:ok, view, _} = live(build_conn(), "/loom/execution?workspace=studio&resource_tab=sandboxes")
    assert has_element?(view, "#sandbox-cards", "observed-resource")
    assert has_element?(view, "#sandbox-cards .loom-badge", "Stopped")
    assert has_element?(view, "#sandbox-cards dd", "Requested")
    assert has_element?(view, "#sandbox-cards h2", "Browser validation")
    assert has_element?(view, "#sandbox-cards dd", "eu-west")
    assert has_element?(view, "#sandboxes-table td", "1.25 cores")
    assert has_element?(view, "#sandboxes-table td", "256.0 MiB")

    [href] =
      view
      |> element("#sandbox-cards a")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("a")
      |> LazyHTML.attribute("href")

    assert URI.parse(href).path == "/loom/runs/#{id}"
    assert URI.decode_query(URI.parse(href).query)["attempt"] == attempt.attempt_id

    Application.put_env(:dashboard_host, :sandbox_observations, [
      %{observation | observed_at_unix_ms: observation.observed_at_unix_ms - 60_000}
    ])

    send(view.pid, :refresh)
    assert has_element?(view, "#sandbox-cards .loom-badge", "Unknown")
    assert has_element?(view, "#sandboxes-table", "Last report: Stopped")
    refute has_element?(view, "#sandboxes-table td", "1.25 cores")
    refute has_element?(view, "#sandboxes-table td", "256.0 MiB")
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
    assert has_element?(view, "#execution-nav[aria-current='page']")
    assert has_element?(view, "[data-executor='demo-healthy']", "Connected")
    assert has_element?(view, "[data-executor='demo-healthy']", "fixture.draft")
    assert has_element?(view, "[data-executor='demo-stale']", "Unknown")
    refute has_element?(view, "#capacity-control")
    view |> element("#sandboxes-nav") |> render_click()
    assert has_element?(view, "#sandboxes-empty", "No authorized sandbox mappings")
    refute has_element?(view, "#executor-inventory")
    view |> element("#capacity-nav") |> render_click()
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
