# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.Release do
  @moduledoc "Explicit migration entry point; never called by runtime startup."
  def migrate do
    runtime = Application.fetch_env!(:dashboard_host, :postgres)
    runtime = Map.put(runtime, :password, &DashboardHost.Secrets.password!/0)

    admin = %{
      runtime
      | username: "loom_migrator",
        password: fn ->
          System.fetch_env!("LOOM_PG_ADMIN_PASSWORD_FILE") |> File.read!() |> String.trim()
        end
    }

    :ok = DashboardHost.Database.prepare(admin, runtime)
    IO.puts("Loom and dashboard schemas ready; runtime permissions verified")
  end
end
