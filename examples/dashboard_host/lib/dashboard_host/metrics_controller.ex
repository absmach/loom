# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.MetricsController do
  use Phoenix.Controller, formats: [:html]

  def show(conn, _params) do
    conn = put_resp_header(conn, "cache-control", "private, no-store")

    with {:ok, access} <- DashboardHost.Access.resolve(get_session(conn)),
         {:ok, body} <- Loom.Telemetry.prometheus(access.instance, access.context) do
      conn
      |> put_resp_header("content-type", Loom.Telemetry.content_type())
      |> send_resp(200, body)
    else
      {:error, %{code: :forbidden}} -> send_resp(conn, 403, "Telemetry unavailable")
      {:error, :forbidden} -> send_resp(conn, 403, "Telemetry unavailable")
      _ -> send_resp(conn, 503, "Telemetry unavailable")
    end
  end
end
