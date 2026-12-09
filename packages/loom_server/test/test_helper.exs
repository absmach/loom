# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# An action the engine does not list (loom_authorization:actions/0) fails the suite.
Application.put_env(:loom_core, :strict_actions, true)

defmodule Loom.ServerTestStorage do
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

  {:ok, pool} = Loom.Postgres.start_pool(:loom_server_test_pool, config)
  :persistent_term.put({Loom.ServerTestStorage, :storage}, {:postgres, pool})
  ExUnit.start(assert_receive_timeout: 2_000)
  ExUnit.after_suite(fn _ -> Loom.Postgres.stop_pool(pool) end)
else
  ExUnit.start(exclude: [:postgres])
end

if System.get_env("LOOM_S6_PG_TEST") != "1",
  do: ExUnit.configure(exclude: [:s6_postgres | ExUnit.configuration()[:exclude]])
