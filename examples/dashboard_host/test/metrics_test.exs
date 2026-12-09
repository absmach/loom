# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.MetricsTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Plug.Conn
  @endpoint DashboardHost.Endpoint

  test "scrape uses current session and telemetry authority, with no cached response" do
    conn = build_conn() |> put_req_header("accept", "text/plain") |> get("/demo/metrics")
    text = response(conn, 200)
    assert text =~ "# TYPE loom_api_duration_seconds histogram"
    assert get_resp_header(conn, "content-type") == [Loom.Telemetry.content_type()]
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    refute text =~ "dashboard-demo"
    refute text =~ "fixture-grant"
    refute text =~ "wf-"
    Application.put_env(:dashboard_host, :allow_telemetry, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_telemetry) end)
    conn = build_conn() |> get("/demo/metrics?actor=admin&tenant=other")
    refute response(conn, 403) =~ "loom_api"
    Application.put_env(:dashboard_host, :allow_telemetry, true)
    conn = build_conn() |> init_test_session(%{demo_user: "forged"}) |> get("/demo/metrics")
    refute response(conn, 403) =~ "loom_api"
  end
end
