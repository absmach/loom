# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomService.Dashboard.Router do
  @moduledoc false
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import Loom.Dashboard.Router
  alias LoomService.Dashboard.{Pages, SignIn}

  # The dashboard may call a decoding service the person set up for encrypted data.
  @content_security_policy Enum.join(
                             [
                               "default-src 'self'",
                               "style-src 'self' 'unsafe-inline'",
                               "img-src 'self' data:",
                               "connect-src 'self' https: http://localhost:* http://127.0.0.1:*",
                               "object-src 'none'",
                               "base-uri 'self'",
                               "form-action 'self'",
                               "frame-ancestors 'none'"
                             ],
                             "; "
                           )

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {Pages, :root})
    plug(:protect_from_forgery)

    plug(:put_secure_browser_headers, %{
      "content-security-policy" => @content_security_policy,
      "referrer-policy" => "same-origin"
    })
  end

  pipeline :signed_in do
    plug(SignIn, :require)
  end

  scope "/" do
    pipe_through(:browser)
    get("/sign-in", LoomService.Dashboard.Controller, :sign_in)
    post("/sign-in", LoomService.Dashboard.Controller, :create_session)
    post("/sign-out", LoomService.Dashboard.Controller, :sign_out)
  end

  scope "/" do
    pipe_through([:browser, :signed_in])
    get("/", LoomService.Dashboard.Controller, :home)
    get("/start", LoomService.Dashboard.Controller, :start)
    post("/start", LoomService.Dashboard.Controller, :create_run)

    loom_dashboard("/loom",
      resolver: LoomService.Dashboard.Access,
      account: {Pages, :account},
      runs_actions: {Pages, :start_button},
      workflow_actions: {Pages, :start_link}
    )
  end
end
