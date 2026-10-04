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
