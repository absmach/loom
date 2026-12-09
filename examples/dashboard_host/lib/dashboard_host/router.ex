# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.Router do
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import Loom.Dashboard.Router

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {DashboardHost.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
    plug(:demo_session)
  end

  pipeline :metrics do
    plug(:fetch_session)
    plug(:demo_session)
    plug(:put_secure_browser_headers)
  end

  post("/hooks/:id", DashboardHost.WebhookController, :receive_event)

  scope "/demo" do
    pipe_through(:metrics)
    get("/metrics", DashboardHost.MetricsController, :show)
  end

  scope "/" do
    pipe_through(:browser)
    get("/", DashboardHost.DemoController, :index)
    post("/demo/runs", DashboardHost.DemoController, :create)
    get("/demo/webhooks/:id/credentials", DashboardHost.WebhookController, :credentials)

    get(
      "/demo/artifacts/:workflow_id/:step_id/:attempt_id/:artifact",
      DashboardHost.ArtifactController,
      :show
    )

    loom_dashboard("/loom",
      resolver: DashboardHost.Access,
      runs_actions: {DashboardHost.Layouts, :sample_run}
    )
  end

  # Local fixture host only. Real products use their authenticated browser pipeline.
  defp demo_session(conn, _) do
    if get_session(conn, :demo_user), do: conn, else: put_session(conn, :demo_user, "operator")
  end
end
