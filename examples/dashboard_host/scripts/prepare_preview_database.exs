# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Administrative setup only: mix run --no-start scripts/prepare_preview_database.exs.
# The launcher provides the owned preview directory; no running host is started.
defmodule DashboardHost.PreviewDatabase do
  def config(role) do
    state = System.fetch_env!("LOOM_PG_PREVIEW_STATE")
    file = Path.join(state, if(role == :admin, do: "admin.password", else: "runtime.password"))
    %{type: :regular, mode: mode} = File.lstat!(file)
    0 = Bitwise.band(mode, 0o077)
    password = file |> File.read!() |> String.trim()
    true = Regex.match?(~r/\A[0-9a-f]{64}\z/, password)

    %{
      host: "127.0.0.1",
      port: String.to_integer(System.fetch_env!("LOOM_PG_PORT")),
      database: "loom_preview",
      username: if(role == :admin, do: "loom_migrator", else: "loom_runtime"),
      password: password,
      tls: :local
    }
  end

  def prepare do
    :ok = DashboardHost.Database.prepare(config(:admin), config(:runtime))
    IO.puts("PREVIEW_SCHEMA_READY core=9 host=2 runtime=verified")
  end
end

try do
  DashboardHost.PreviewDatabase.prepare()
rescue
  _ ->
    IO.puts(
      :stderr,
      "Preview schema setup failed; check database readiness, credentials and schema compatibility"
    )

    System.halt(1)
end
