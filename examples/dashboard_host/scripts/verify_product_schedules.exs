# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"1" = System.fetch_env!("LOOM_PG_DASHBOARD_TEST")
{:ok, _} = Application.ensure_all_started(:loom_elixir)

{:ok, pool} =
  Loom.Postgres.start_pool(:product_native_pool, %{
    host: "127.0.0.1",
    port: String.to_integer(System.fetch_env!("LOOM_PG_PORT")),
    database: "loom_pg4_dashboard_test",
    username: "loom_runtime",
    password: System.fetch_env!("LOOM_PG_TEST_RUNTIME_PASSWORD"),
    tls: :local
  })

:code.add_patha(
  Path.wildcard(Path.join(to_string(:code.root_dir()), "lib/eunit-*/ebin"))
  |> hd()
  |> String.to_charlist()
)

:code.add_patha(
  Path.expand("../../../_build/test/lib/loom_core/test", __DIR__)
  |> String.to_charlist()
)

:persistent_term.put(:loom_pg_test_instance, %{pool: pool, count: :counters.new(1, [:atomics])})
:ok = :eunit.test([:loom_cron_tests, :loom_schedule_tests], [:verbose])
:persistent_term.erase(:loom_pg_test_instance)
Loom.Postgres.stop_pool(pool)
