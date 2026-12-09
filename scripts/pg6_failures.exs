# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

Code.require_file("pg6_database.exs", __DIR__)
{:ok, _} = Application.ensure_all_started(:loom_elixir)

config =
  PG6.Database.config()
  |> Map.merge(%{pool_size: 2, checkout_timeout_ms: 100, lock_timeout_ms: 100})

{:ok, pool} = Loom.Postgres.start_pool(:pg6_fault_pool, config)
parent = self()

holders =
  for _ <- 1..2 do
    spawn_monitor(fn ->
      :loom_pg_pool.with_connection(pool, fn connection ->
        send(parent, {:held, self(), connection})
        receive do: (:release -> :ok)
      end)
    end)
  end

for _ <- 1..2 do
  receive do: ({:held, _, _} -> :ok), after: (5000 -> raise "pool fixture timeout")
end

started = System.monotonic_time(:millisecond)

{:error, :pool_timeout} =
  :loom_pg_pool.with_connection(pool, fn _ -> raise "unexpected pool checkout" end)

true = System.monotonic_time(:millisecond) - started < 1000
Enum.each(holders, fn {pid, _} -> send(pid, :release) end)

for {pid, ref} <- holders do
  receive do: ({:DOWN, ^ref, :process, ^pid, _} -> :ok), after: (5000 -> raise "borrower leak")
end

{:ok, _, [{1}]} =
  :loom_pg_pool.with_connection(pool, fn c -> :loom_pg_connection.query(c, "SELECT 1", []) end)

{:ok, admin} = :loom_pg_connection.open(PG6.Database.config(:admin))
{:ok, _, _} = :loom_pg_connection.query(admin, "BEGIN", [])

{:ok, _, _} =
  :loom_pg_connection.query(admin, "LOCK TABLE loom.instances IN ACCESS EXCLUSIVE MODE", [])

{:error, :lock_timeout} =
  :loom_pg_pool.with_connection(pool, fn c ->
    :loom_pg_connection.query(c, "SELECT count(*) FROM loom.instances", [])
  end)

{:ok, _, _} = :loom_pg_connection.query(admin, "ROLLBACK", [])
:epgsql.close(admin)

{:ok, _, [{1}]} =
  :loom_pg_pool.with_connection(pool, fn c -> :loom_pg_connection.query(c, "SELECT 1", []) end)

:ok = Loom.Postgres.stop_pool(pool)
false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
IO.puts("PG6_POOL_AND_LOCK_RECOVERY_PASSED")

# Runtime users must fail closed at PostgreSQL's connection ceiling while reserved
# administrative slots remain usable. Every acquired connection is fixture-owned.
{connections, rejected} =
  Enum.reduce_while(1..17, {[], false}, fn _, {connections, _} ->
    case :loom_pg_connection.open(PG6.Database.config()) do
      {:ok, connection} -> {:cont, {[connection | connections], false}}
      {:error, _} -> {:halt, {connections, true}}
    end
  end)

try do
  true = rejected
  true = length(connections) > 0
  {:ok, admin} = :loom_pg_connection.open(PG6.Database.config(:admin))
  {:ok, _, [{1}]} = :loom_pg_connection.query(admin, "SELECT 1", [])
  :epgsql.close(admin)
after
  Enum.each(connections, &:epgsql.close/1)
end

{:ok, replacement} = :loom_pg_connection.open(PG6.Database.config())
{:ok, _, [{1}]} = :loom_pg_connection.query(replacement, "SELECT 1", [])
:epgsql.close(replacement)
IO.puts("PG6_SERVER_CONNECTION_EXHAUSTION_RECOVERY_PASSED")
