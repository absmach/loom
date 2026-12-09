# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# An action the engine does not list (loom_authorization:actions/0) fails the suite.
Application.put_env(:loom_core, :strict_actions, true)

# The PostgreSQL runner sets up only its own disposable database. Default SDK
# tests remain independent of any external service.
defmodule Loom.PostgresTestStorage do
  def id, do: "sdk-test-#{System.unique_integer([:positive, :monotonic])}"
  def storage, do: :persistent_term.get({__MODULE__, :storage}, :ets)
end

if System.get_env("LOOM_PG_ENGINE_TEST") == "1" do
  config = %{
    host: "127.0.0.1",
    port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
    database: "loom_pg3",
    username: "loom_runtime",
    password: System.fetch_env!("LOOM_PG_TEST_RUNTIME_PASSWORD"),
    tls: :local
  }

  {:ok, pool} = Loom.Postgres.start_pool(:loom_sdk_pg_test_pool, config)
  :persistent_term.put({Loom.PostgresTestStorage, :storage}, {:postgres, pool})
  ExUnit.configure(assert_receive_timeout: 2_000)
  ExUnit.after_suite(fn _ -> Loom.Postgres.stop_pool(pool) end)
end

ExUnit.start()

# Tests tagged :postgres need durable storage; they run only in the PostgreSQL run.
if System.get_env("LOOM_PG_ENGINE_TEST") != "1", do: ExUnit.configure(exclude: [:postgres])
