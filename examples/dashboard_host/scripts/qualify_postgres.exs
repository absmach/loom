# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Run only by check_postgres_dashboard.py on its disposable lifecycle database.
Code.require_file("database.exs", __DIR__)
"loom_pg4_dashboard_lifecycle" = System.fetch_env!("LOOM_PG_DATABASE")
Application.put_env(:dashboard_host, :seed, false)
{:ok, _} = Application.ensure_all_started(:loom_elixir)

{:ok, admin} =
  :loom_pg_connection.open(DashboardHost.TestDatabase.config("loom_pg4_dashboard_lifecycle"))

# Startup must reject an unmigrated host schema without creating a replacement.
{:ok, _, _} =
  :loom_pg_connection.query(
    admin,
    "ALTER TABLE public.dashboard_host_drafts RENAME TO saved_drafts",
    []
  )

try do
  {:error, _} = Application.ensure_all_started(:dashboard_host)
  nil = Process.whereis(:dashboard_host_postgres)
  nil = Process.whereis(DashboardHost.Loom)

  {:ok, _, [{:null}]} =
    :loom_pg_connection.query(admin, "SELECT to_regclass('public.dashboard_host_drafts')", [])
after
  :loom_pg_connection.query(
    admin,
    "ALTER TABLE public.saved_drafts RENAME TO dashboard_host_drafts",
    []
  )

  :epgsql.close(admin)
end

{:ok, _} = Application.ensure_all_started(:dashboard_host)
{:postgres, pool} = DashboardHost.Storage.backend()
false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))

{:error, _} =
  :loom_pg_pool.with_connection(pool, fn connection ->
    :loom_pg_connection.query(
      connection,
      "CREATE TABLE public.forbidden_runtime_ddl(id integer)",
      []
    )
  end)

{:ok, digest} = :loom_protocol.digest(:payload, %{schema_version: 1, value: %{}})

envelope = %{
  schema_version: 1,
  instance_id: "fixture",
  scope: %{application: "test", tenant: "test", resource: "test"},
  workflow_id: "lifecycle",
  task_id: "task",
  attempt_id: "attempt",
  operation_id: "lifecycle",
  operation: "fixture.remote",
  operation_version: "1",
  effect: :idempotent_mutation,
  deadline_unix_ms: System.system_time(:millisecond) + 60_000,
  max_output_bytes: 4096,
  input: %{},
  generation: 1,
  input_digest: digest
}

alias DashboardHost.EffectReceipts, as: Receipts
%{outcome: :running} = accepted = Receipts.start(envelope)
ack = Map.put(accepted, :remote_ref, "lifecycle-remote")
^ack = Receipts.remember_submission(envelope, ack)
%{outcome: :completed} = completed = Receipts.commit(envelope, %{"durable" => true})
# Pool loss must stop the host; recovery requires an explicit application restart.
{:ok, %{restart: :temporary, significant: true}} =
  :supervisor.get_childspec(DashboardHost.Supervisor, {Loom.Instance, "dashboard-demo"})

monitor = Process.monitor(Process.whereis(DashboardHost.Supervisor))
# The host monitor can finish removing the pool concurrently with this call.
true = Loom.Postgres.stop_pool(pool) in [:ok, {:error, :not_found}]

receive do
  {:DOWN, ^monitor, :process, _, _} -> :ok
after
  5000 -> raise "host did not stop after runtime pool loss"
end

# Synchronize with the application controller after its supervisor exited.
await_stopped = fn await_stopped, remaining ->
  if remaining == 0, do: raise("application did not finish stopping")

  if List.keymember?(Application.started_applications(), :dashboard_host, 0) do
    Process.sleep(20)
    await_stopped.(await_stopped, remaining - 1)
  end
end

await_stopped.(await_stopped, 250)
nil = Process.whereis(DashboardHost.Loom)
nil = Process.whereis(:dashboard_host_postgres)
{:ok, _} = Application.ensure_all_started(:dashboard_host)
^completed = Receipts.lookup(envelope)
%{"durable" => true} = Receipts.document(envelope)
^ack = Receipts.submission(envelope)
# Native ownership loss must also shut down the host without reacquiring an epoch.
%{store: {:loom_store_pg, %{owner: owner}}} = :loom_instance.dependencies(DashboardHost.Loom)
monitor = Process.monitor(Process.whereis(DashboardHost.Supervisor))
Process.exit(owner, :kill)

receive do
  {:DOWN, ^monitor, :process, _, _} -> :ok
after
  5000 -> raise "host survived instance ownership loss"
end

await_stopped.(await_stopped, 250)
nil = Process.whereis(DashboardHost.Loom)
nil = Process.whereis(:dashboard_host_postgres)
{:ok, _} = Application.ensure_all_started(:dashboard_host)
^completed = Receipts.lookup(envelope)
^ack = Receipts.submission(envelope)
:ok = Application.stop(:dashboard_host)
nil = Process.whereis(:dashboard_host_postgres)

IO.puts(
  "PostgreSQL startup fails closed, runtime DDL is denied, and pool/host reopen preserves evidence"
)
