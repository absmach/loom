# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Disposable qualification support. Never loaded by the running host.
defmodule DashboardHost.TestDatabase do
  @databases ~w(loom_pg4_dashboard_test loom_pg4_dashboard_retention loom_pg4_dashboard_recovery loom_pg4_dashboard_retry loom_pg4_dashboard_scheduled_retry loom_pg4_dashboard_repair loom_pg4_dashboard_recurring loom_pg4_dashboard_browser loom_pg4_dashboard_lifecycle loom_pg4_dashboard_package)

  def config(database) when database in @databases do
    "1" = System.fetch_env!("LOOM_PG_DASHBOARD_TEST")

    %{
      host: "127.0.0.1",
      port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
      database: database,
      username: "loom_migrator",
      password: System.fetch_env!("LOOM_PG_TEST_MIGRATOR_PASSWORD"),
      tls: :local
    }
  end

  def prepare do
    {:ok, _} = Application.ensure_all_started(:loom_elixir)

    for database <- @databases do
      admin = config(database)
      {:ok, %{schema_version: 21}} = Loom.Postgres.migrate(admin)
      :ok = Loom.Postgres.grant_runtime(admin, "loom_runtime")
      {:ok, connection} = :loom_pg_connection.open(admin)

      try do
        for file <- Path.wildcard(Path.expand("../priv/postgres/*.sql", __DIR__)) do
          results = :epgsql.squery(connection, File.read!(file))
          true = Enum.all?(results, &match?({:ok, _, _}, &1))
        end
      after
        :epgsql.close(connection)
      end
    end
  end
end
