# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.Database do
  @moduledoc "Explicit schema preparation shared by local launchers and the Compose release."
  def prepare(admin, runtime) do
    {:ok, _} = Application.ensure_all_started(:loom_elixir)
    {:ok, %{schema_version: 21}} = Loom.Postgres.migrate(admin)
    :ok = Loom.Postgres.grant_runtime(admin, "loom_runtime")
    {:ok, connection} = :loom_pg_connection.open(admin)

    try do
      {:ok, _, [{database, username}]} =
        query(connection, "SELECT current_database(), current_user")

      true = database == admin.database and username == admin.username

      command(connection, "BEGIN")
      query(connection, "SELECT pg_advisory_xact_lock(7107001)")

      command(connection, """
      CREATE TABLE IF NOT EXISTS public.dashboard_host_schema_migrations (
        version integer PRIMARY KEY, checksum bytea NOT NULL
      )
      """)

      files = Path.wildcard(Application.app_dir(:dashboard_host, "priv/postgres/*.sql"))

      {:ok, _, installed} =
        query(
          connection,
          "SELECT version, checksum FROM public.dashboard_host_schema_migrations ORDER BY version"
        )

      true = Enum.all?(installed, fn {version, _} -> version in 1..length(files) end)

      for {file, version} <- Enum.with_index(files, 1) do
        sql = File.read!(file)
        checksum = :crypto.hash(:sha256, sql)

        case List.keyfind(installed, version, 0) do
          nil ->
            body = sql |> String.replace("BEGIN;", "") |> String.replace("COMMIT;", "")
            results = :epgsql.squery(connection, body)
            true = is_list(results) and Enum.all?(results, &match?({:ok, _, _}, &1))

            {:ok, 1} =
              :loom_pg_connection.query(
                connection,
                "INSERT INTO public.dashboard_host_schema_migrations VALUES ($1, $2)",
                [version, checksum]
              )

          {^version, ^checksum} ->
            :ok

          _ ->
            raise "Incompatible preview host schema"
        end
      end

      command(connection, "COMMIT")
    after
      :epgsql.close(connection)
    end

    {:ok, pool} = Loom.Postgres.start_pool(:preview_schema_check, runtime)

    try do
      true = DashboardHost.PostgresEffects.ready?(pool)

      {:ok, _, [{false, false, false, false, true}]} =
        :loom_pg_pool.with_connection(pool, fn connection ->
          query(connection, """
          SELECT rolsuper, rolcreatedb, rolcreaterole,
                 has_schema_privilege(current_user, 'public', 'CREATE'),
                 has_table_privilege(current_user, 'public.dashboard_host_drafts', 'INSERT')
          FROM pg_roles WHERE rolname = current_user
          """)
        end)
    after
      Loom.Postgres.stop_pool(pool)
    end

    :ok
  end

  defp query(connection, sql), do: :loom_pg_connection.query(connection, sql, [])

  defp command(connection, sql) do
    {:ok, _, _} = :epgsql.squery(connection, sql)
    :ok
  end
end
