# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.TestStorage do
  def storage, do: :persistent_term.get({__MODULE__, :storage}, :ets)
end

if System.get_env("LOOM_PG_CODE_TEST") == "1" do
  config = %{
    host: "127.0.0.1",
    port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
    database: "loom_pg6_code_test",
    username: "loom_runtime",
    password: System.fetch_env!("LOOM_PG_TEST_RUNTIME_PASSWORD"),
    tls: :local
  }

  {:ok, pool} = Loom.Postgres.start_pool(:loom_code_test_pool, config)
  :persistent_term.put({Loom.Code.TestStorage, :storage}, {:postgres, pool})

  ExUnit.after_suite(fn _ ->
    false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
    Loom.Postgres.stop_pool(pool)
  end)
end

ExUnit.start(exclude: if(System.get_env("LOOM_PG_CODE_TEST") == "1", do: [], else: [:postgres]))
