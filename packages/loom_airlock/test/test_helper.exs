# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Airlock.TestStorage do
  def storage, do: :persistent_term.get({__MODULE__, :storage}, :ets)
end

if System.get_env("LOOM_SERVER_PG_TEST") == "1" do
  config = %{
    host: "127.0.0.1",
    port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
    database: "loom_pg_server",
    username: "loom_runtime",
    password: System.fetch_env!("LOOM_PG_TEST_RUNTIME_PASSWORD"),
    tls: :local
  }

  {:ok, pool} = Loom.Postgres.start_pool(:loom_airlock_test_pool, config)
  :persistent_term.put({Loom.Airlock.TestStorage, :storage}, {:postgres, pool})
  ExUnit.start()
  ExUnit.after_suite(fn _ -> Loom.Postgres.stop_pool(pool) end)
else
  ExUnit.start()
end
