# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Disposable qualification support. Never loaded by the running host.
defmodule EmbeddedHost.TestDatabase do
  @databases ~w(loom_pg4_embedded_path loom_pg4_embedded_git loom_pg4_embedded_release loom_pg4_embedded_lifecycle)

  def config(database) when database in @databases do
    "1" = System.fetch_env!("LOOM_PG_EMBEDDED_TEST")

    %{
      host: "127.0.0.1",
      port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
      database: database,
      username: "loom_migrator",
      password: System.fetch_env!("LOOM_PG_TEST_MIGRATOR_PASSWORD"),
      tls: :local
    }
  end

  def prepare(database) do
    {:ok, _} = Application.ensure_all_started(:loom_elixir)
    admin = config(database)
    {:ok, %{schema_version: 21}} = Loom.Postgres.migrate(admin)
    :ok = Loom.Postgres.grant_runtime(admin, "loom_runtime")
  end
end
