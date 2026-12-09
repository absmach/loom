# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.Endpoint do
  use Phoenix.Endpoint, otp_app: :dashboard_host

  @session_options [
    store: :cookie,
    key: "_loom_dashboard_demo",
    signing_salt: "demo-session",
    same_site: "Lax"
  ]
  socket("/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: @session_options]],
    longpoll: false
  )

  plug(Plug.Static,
    at: "/loom-assets",
    from: {:loom_dashboard, "priv/static"},
    gzip: false,
    only: ~w(v1)
  )

  plug(Plug.Static, at: "/assets", from: {:dashboard_host, "priv/static/assets"}, gzip: false)
  plug(Plug.RequestId)

  plug(Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    body_reader: {DashboardHost.WebhookBody, :read_body, []},
    json_decoder: Jason
  )

  plug(Plug.MethodOverride)
  plug(Plug.Head)
  plug(Plug.Session, @session_options)
  plug(DashboardHost.Router)
end
