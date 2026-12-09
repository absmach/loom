# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Explicit administrative setup for uniquely-owned PG-6 databases.
"1" = System.fetch_env!("LOOM_PG6_FIXTURE")

defmodule PG6.Database do
  def config(role \\ :runtime) do
    %{
      host: "127.0.0.1",
      port: String.to_integer(System.fetch_env!("LOOM_PG_PORT")),
      database: System.fetch_env!("LOOM_PG_DATABASE"),
      username: if(role == :admin, do: "loom_migrator", else: "loom_runtime"),
      password:
        System.fetch_env!(
          if(role == :admin, do: "LOOM_PG_ADMIN_PASSWORD", else: "LOOM_PG_PASSWORD")
        ),
      tls: :local,
      pool_size: 8
    }
  end

  def migrate do
    {:ok, _} = Application.ensure_all_started(:loom_elixir)
    {:ok, %{schema_version: 21}} = Loom.Postgres.migrate(config(:admin))
    :ok = Loom.Postgres.grant_runtime(config(:admin), "loom_runtime")
    {:ok, connection} = :loom_pg_connection.open(config(:admin))

    for host <-
          Path.wildcard(Path.expand("../examples/dashboard_host/priv/postgres/*.sql", __DIR__)) do
      results = :epgsql.squery(connection, File.read!(host))
      true = Enum.all?(results, &match?({:ok, _, _}, &1))
    end

    results =
      :epgsql.squery(
        connection,
        "CREATE TABLE public.pg6_authority(key bytea NOT NULL); CREATE TABLE public.pg6_markers(id text PRIMARY KEY); GRANT SELECT ON public.pg6_authority,public.pg6_markers TO loom_runtime"
      )

    true = Enum.all?(results, &match?({:ok, _, _}, &1))

    {:ok, 1} =
      :loom_pg_connection.query(connection, "INSERT INTO public.pg6_authority VALUES($1)", [
        :crypto.strong_rand_bytes(32)
      ])

    :epgsql.close(connection)
  end

  def start_host do
    Application.put_env(:dashboard_host, :seed, false)
    {:ok, _} = Application.ensure_all_started(:loom_elixir)
    {:ok, connection} = :loom_pg_connection.open(config())

    {:ok, _, [{key}]} =
      :loom_pg_connection.query(connection, "SELECT key FROM public.pg6_authority", [])

    :epgsql.close(connection)
    {:ok, _} = Application.ensure_all_started(:dashboard_host)
    Application.put_env(:dashboard_host, :receipt_key, key)
    false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
    %{store: {:loom_store_pg, _}} = :loom_instance.dependencies(DashboardHost.Loom)
  end
end

if System.argv() == ["migrate"], do: PG6.Database.migrate()
