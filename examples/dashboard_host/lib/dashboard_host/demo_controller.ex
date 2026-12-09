# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.DemoController do
  use Phoenix.Controller, formats: [:html]
  def index(conn, _), do: redirect(conn, to: "/loom/overview")

  def create(conn, _) do
    if get_session(conn, :demo_user) == "operator" do
      id =
        if DashboardHost.Service.enabled?(),
          do: DashboardHost.Service.submit_sample(),
          else: DashboardHost.Demo.launch("Live draft · New sample", "stream", 3000)

      redirect(conn, to: "/loom/runs/" <> id)
    else
      send_resp(conn, 403, "Demo access denied")
    end
  end
end
