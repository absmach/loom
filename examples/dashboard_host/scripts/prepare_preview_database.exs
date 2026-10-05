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
    {:ok, _} = Application.ensure_all_started(:loom_elixir)
    admin = config(:admin)
    {:ok, %{schema_version: 14}} = Loom.Postgres.migrate(admin)
    :ok = Loom.Postgres.grant_runtime(admin, "loom_runtime")
    {:ok, connection} = :loom_pg_connection.open(admin)

    try do
      {:ok, _, [{"loom_preview", "loom_migrator"}]} =
        query(connection, "SELECT current_database(), current_user")

      command(connection, "BEGIN")
      query(connection, "SELECT pg_advisory_xact_lock(7107001)")

      command(connection, """
      CREATE TABLE IF NOT EXISTS public.dashboard_host_schema_migrations (
        version integer PRIMARY KEY, checksum bytea NOT NULL
      )
      """)

      files = Path.wildcard(Path.expand("../priv/postgres/*.sql", __DIR__))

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

    {:ok, pool} = Loom.Postgres.start_pool(:preview_schema_check, config(:runtime))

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

    IO.puts("PREVIEW_SCHEMA_READY core=9 host=2 runtime=verified")
  end

  defp query(connection, sql), do: :loom_pg_connection.query(connection, sql, [])

  defp command(connection, sql) do
    {:ok, _, _} = :epgsql.squery(connection, sql)
    :ok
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
