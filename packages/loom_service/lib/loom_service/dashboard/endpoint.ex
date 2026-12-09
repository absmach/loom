# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomService.Dashboard.Endpoint do
  @moduledoc false
  use Phoenix.Endpoint, otp_app: :loom_service

  socket("/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: {__MODULE__, :session_options, []}]],
    longpoll: false
  )

  plug(Plug.Static,
    at: "/loom-assets",
    from: {:loom_dashboard, "priv/static"},
    gzip: false,
    only: ~w(v1)
  )

  # The browser side of Phoenix comes from the dependencies, so it always fits them.
  plug(Plug.Static,
    at: "/assets",
    from: {:phoenix, "priv/static"},
    gzip: false,
    only: ~w(phoenix.min.js)
  )

  plug(Plug.Static,
    at: "/assets",
    from: {:phoenix_live_view, "priv/static"},
    gzip: false,
    only: ~w(phoenix_live_view.min.js)
  )

  plug(Plug.Static,
    at: "/assets",
    from: {:loom_service, "priv/static"},
    gzip: false,
    only: ~w(app.js service.css)
  )

  plug(Plug.Parsers, parsers: [:urlencoded], pass: ["text/html"], length: 1_000_000)
  plug(Plug.Head)
  plug(:session)
  plug(LoomService.Dashboard.Router)

  @doc false
  def session_options do
    [
      store: :cookie,
      key: "_loom_page",
      signing_salt: "loom page",
      same_site: "Lax",
      http_only: true,
      secure: LoomService.Dashboard.config().secure
    ]
  end

  defp session(conn, _), do: Plug.Session.call(conn, Plug.Session.init(session_options()))
end
