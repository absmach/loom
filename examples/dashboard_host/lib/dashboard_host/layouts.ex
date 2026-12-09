# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.Layouts do
  use Phoenix.Component

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <link rel="icon" type="image/svg+xml" href="/loom-assets/v1/favicon.svg" />
        <title>{assigns[:page_title] || "Loom"}</title>
        <link rel="stylesheet" href="/loom-assets/v1/dashboard.css" />
        <link rel="stylesheet" href="/assets/demo.css" />
        <script defer src="/assets/app.js">
        </script>
      </head>
      <body>
        {@inner_content}
      </body>
    </html>
    """
  end

  def sample_run(assigns) do
    ~H"""
    <.form
      :if={Map.get(@access, :workspace) == "studio" && @access.context.actor.id == "demo-operator"}
      for={%{}}
      action="/demo/runs"
      method="post"
      id="sample-run-form"
    >
      <button class="loom-button loom-button-primary" type="submit">Start a sample run</button>
    </.form>
    """
  end
end
