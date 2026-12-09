# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Qualification-only setup; never loaded by the product application.
"1" = System.fetch_env!("LOOM_PG_CODE_TEST")
{:ok, _} = Application.ensure_all_started(:loom_elixir)

for database <-
      ~w(loom_pg6_code_test loom_pg6_code_crash loom_pg6_code_inspection loom_pg6_code_release) do
  config = %{
    host: "127.0.0.1",
    port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
    database: database,
    username: "loom_migrator",
    password: System.fetch_env!("LOOM_PG_TEST_MIGRATOR_PASSWORD"),
    tls: :local
  }

  {:ok, %{schema_version: 21}} = Loom.Postgres.migrate(config)
  :ok = Loom.Postgres.grant_runtime(config, "loom_runtime")
end

false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
