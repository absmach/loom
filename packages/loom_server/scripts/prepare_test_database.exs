# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Called only by scripts/check_postgres_server.py for its owned disposable database.
"1" = System.fetch_env!("LOOM_SERVER_PG_TEST")

config = %{
  host: "127.0.0.1",
  port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
  database: "loom_pg_server",
  username: "loom_migrator",
  password: System.fetch_env!("LOOM_PG_TEST_MIGRATOR_PASSWORD"),
  tls: :local
}

{:ok, _} = Loom.Postgres.migrate(config)
:ok = Loom.Postgres.grant_runtime(config, "loom_runtime")

# Product receiver fixture, deliberately outside Loom's schema and migrations.
{:ok, conn} = :loom_pg_connection.open(config)

try do
  for sql <- [
        "CREATE TABLE public.lease_receiver(id text PRIMARY KEY, fence bigint NOT NULL, holder text, expires bigint, active boolean NOT NULL, revoked boolean NOT NULL DEFAULT false, writes bigint NOT NULL)",
        "CREATE TABLE public.lease_receiver_receipts(id text NOT NULL, receipt text NOT NULL, fence bigint NOT NULL, holder text NOT NULL, expires bigint NOT NULL, revoked boolean NOT NULL DEFAULT false, PRIMARY KEY(id,receipt))",
        "GRANT SELECT, INSERT, UPDATE, DELETE ON public.lease_receiver, public.lease_receiver_receipts TO loom_runtime"
      ] do
    {:ok, _, _} = :loom_pg_connection.query(conn, sql, [])
  end
after
  :epgsql.close(conn)
end
