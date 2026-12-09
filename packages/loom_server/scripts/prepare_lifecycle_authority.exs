# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Owned disposable qualification database only.
"1" = System.fetch_env!("LOOM_SERVER_PG_TEST")

config = %{
  host: "127.0.0.1",
  port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
  database: "loom_s5_authority",
  username: "loom_migrator",
  password: System.fetch_env!("LOOM_PG_TEST_MIGRATOR_PASSWORD"),
  tls: :local
}

{:ok, %{schema_version: 21}} = Loom.Postgres.migrate(config)
:ok = Loom.Postgres.grant_runtime(config, "loom_runtime")
{:ok, conn} = :loom_pg_connection.open(config)

try do
  for sql <- [
        "CREATE TABLE public.s5_effects(call_id bytea PRIMARY KEY, app text NOT NULL, attempt_id bytea NOT NULL, units bigint NOT NULL, tokens bigint NOT NULL, writes bigint NOT NULL)",
        "CREATE TABLE public.s5_resource(id text PRIMARY KEY, fence bigint NOT NULL, holder text, writes bigint NOT NULL)",
        "GRANT SELECT,INSERT,UPDATE,DELETE ON public.s5_effects,public.s5_resource TO loom_runtime"
      ],
      do: {:ok, _, _} = :loom_pg_connection.query(conn, sql, [])
after
  :epgsql.close(conn)
end
