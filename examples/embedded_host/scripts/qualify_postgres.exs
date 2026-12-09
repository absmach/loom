# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

Code.require_file("database.exs", __DIR__)
"loom_pg4_embedded_lifecycle" = database = System.fetch_env!("LOOM_PG_DATABASE")
{:ok, _} = Application.ensure_all_started(:loom_elixir)

# Pool startup may validate but must never migrate an empty database or fall back.
{:error, _} = Application.ensure_all_started(:embedded_host)
nil = Process.whereis(:embedded_host_postgres)
nil = Process.whereis(EmbeddedHost.A)
nil = Process.whereis(EmbeddedHost.B)
false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
{:ok, admin} = :loom_pg_connection.open(EmbeddedHost.TestDatabase.config(database))
{:ok, _, [{:null}]} = :loom_pg_connection.query(admin, "SELECT to_regnamespace('loom')", [])
:epgsql.close(admin)
:ok = EmbeddedHost.TestDatabase.prepare(database)
{:ok, _} = Application.ensure_all_started(:embedded_host)
:ok = EmbeddedHost.run()
context = EmbeddedHost.context()
{:ok, %{workflows: before_a}} = Loom.list(EmbeddedHost.A, context)
{:ok, %{workflows: before_b}} = Loom.list(EmbeddedHost.B, context)

await_stopped = fn await_stopped, remaining ->
  if remaining == 0, do: raise("application did not finish stopping")

  if List.keymember?(Application.started_applications(), :embedded_host, 0) do
    Process.sleep(20)
    await_stopped.(await_stopped, remaining - 1)
  end
end

for failure <- [:pool, EmbeddedHost.A, EmbeddedHost.B] do
  {:postgres, pool} = EmbeddedHost.Storage.backend()

  {:error, _} =
    :loom_pg_pool.with_connection(pool, fn connection ->
      :loom_pg_connection.query(
        connection,
        "CREATE TABLE public.forbidden_runtime_ddl(id integer)",
        []
      )
    end)

  for id <- ["example-a", "example-b"] do
    {:ok, %{restart: :temporary, significant: true}} =
      :supervisor.get_childspec(EmbeddedHost.Supervisor, {Loom.Instance, id})
  end

  monitor = Process.monitor(Process.whereis(EmbeddedHost.Supervisor))

  if failure == :pool do
    true = Loom.Postgres.stop_pool(pool) in [:ok, {:error, :not_found}]
  else
    %{store: {:loom_store_pg, %{owner: owner}}} = :loom_instance.dependencies(failure)
    Process.exit(owner, :kill)
  end

  receive do
    {:DOWN, ^monitor, :process, _, _} -> :ok
  after
    5000 -> raise "host did not stop after #{inspect(failure)} loss"
  end

  await_stopped.(await_stopped, 250)
  nil = Process.whereis(EmbeddedHost.A)
  nil = Process.whereis(EmbeddedHost.B)
  nil = Process.whereis(:embedded_host_postgres)
  {:ok, _} = Application.ensure_all_started(:embedded_host)
  {:ok, %{workflows: ^before_a}} = Loom.list(EmbeddedHost.A, context)
  {:ok, %{workflows: ^before_b}} = Loom.list(EmbeddedHost.B, context)
  false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
end

:ok = Application.stop(:embedded_host)
nil = Process.whereis(:embedded_host_postgres)
IO.puts("PostgreSQL embedded schema, pool and both instance ownership checks passed")
