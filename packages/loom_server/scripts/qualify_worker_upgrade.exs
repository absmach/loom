# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Owned disposable database only. Qualify schema 9 -> 14 without loading host atoms.
"1" = System.fetch_env!("LOOM_SERVER_PG_TEST")

config = %{
  host: "127.0.0.1",
  port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
  database: "loom_pg_server",
  username: "loom_migrator",
  password: System.fetch_env!("LOOM_PG_TEST_MIGRATOR_PASSWORD"),
  tls: :local
}

{:ok, %{schema_version: 9}} = :loom_pg_migrations.migrate(config, 9)
{:ok, conn} = :loom_pg_connection.open(config)
q = fn sql, args -> :loom_pg_connection.query(conn, sql, args) end
encode = &:loom_pg_records.encode/1
instance = "remote-upgrade-fixture"

{:ok, 1} =
  q.("INSERT INTO loom.instances(instance_id,activation,payload) VALUES ($1,'ready',$2)", [
    instance,
    encode.(%{})
  ])

{:ok, 1} =
  q.(
    "INSERT INTO loom.workflows(instance_id,workflow_id,status,revision,payload,scope) VALUES ($1,'w','active',0,$2,$3)",
    [instance, encode.(%{}), encode.(%{application: "upgrade", tenant: "a", resource: "runs"})]
  )

rows =
  for {id, result} <- [
        {"inline", %{remote_worker: %{state: :started}, host: :migration_host_atom}},
        {"split", {"loom.pg.collection", "attempt-v1", 1}},
        {"local", %{host: :migration_host_atom}}
      ] do
    record =
      {:execution, id, "w", :undefined, 1, :running, 0, 0, 0, :undefined, :undefined, "", result}

    bytes =
      encode.(record)
      |> :binary.replace("migration_host_atom", "unloaded_remote_migration_host_95138", [:global])

    {:ok, 1} =
      q.(
        "INSERT INTO loom.attempts(instance_id,workflow_id,attempt_id,attempt_number,status,capacity_held,reconciliation_pending,payload) VALUES ($1,'w',$2,1,'running',true,false,$3)",
        [instance, id, bytes]
      )

    {id, bytes}
  end

{:ok, 1} =
  q.(
    "INSERT INTO loom.attempt_fields(instance_id,attempt_id,field_key,payload) VALUES ($1,'split',$2,$3)",
    [instance, encode.(:remote_worker), encode.(%{state: :started})]
  )

{:ok, 1} =
  q.(
    "INSERT INTO loom.attempts(instance_id,workflow_id,attempt_id,attempt_number,status,capacity_held,reconciliation_pending,payload) VALUES ($1,'w','broken',1,'running',true,false,'broken')",
    [instance]
  )

{:error, :migration_failed} = Loom.Postgres.migrate(config)
{:ok, _, [{:null}]} = q.("SELECT to_regclass('loom.attempts_remote_pending')", [])
{:ok, %{schema_version: 9}} = :loom_pg_migrations.migrate(config, 9)

{:ok, 1} =
  q.("DELETE FROM loom.attempts WHERE instance_id=$1 AND attempt_id='broken'", [instance])

{:ok, %{schema_version: 13}} = :loom_pg_migrations.migrate(config, 13)
{:ok, _, [{:null}]} = q.("SELECT to_regclass('loom.recovery_retired_scopes')", [])
{:ok, %{schema_version: 21}} = Loom.Postgres.migrate(config)

{:ok, _, [{"loom.recovery_retired_scopes"}]} =
  q.("SELECT to_regclass('loom.recovery_retired_scopes')::text", [])

{:ok, _, [{account_bytes}]} =
  q.("SELECT account_scope FROM loom.workflows WHERE instance_id=$1", [instance])

%{application: "upgrade", tenant: "a"} = :loom_pg_records.decode(account_bytes)

{:ok, _, [{"loom.workflows_account"}]} =
  q.("SELECT to_regclass('loom.workflows_account')::text", [])

{:ok, _, projected} =
  q.(
    "SELECT attempt_id,remote_worker,payload FROM loom.attempts WHERE instance_id=$1 ORDER BY attempt_id",
    [instance]
  )

for {id, remote, bytes} <- projected do
  true = remote == (id != "local")
  {^id, ^bytes} = List.keyfind(rows, id, 0)
end

false =
  try do
    :erlang.binary_to_existing_atom("unloaded_remote_migration_host_95138", :utf8)
    true
  rescue
    ArgumentError -> false
  end

{:ok, _, _} = q.("SET enable_seqscan=off", [])

for {sql, index} <- [
      {"SELECT payload FROM loom.attempts WHERE instance_id=$1 AND remote_worker AND status='running' ORDER BY attempt_id LIMIT 32",
       "attempts_remote_pending"},
      {"SELECT count(*) FROM loom.attempts WHERE instance_id=$1 AND remote_worker AND capacity_held",
       "attempts_remote_held"},
      {"SELECT payload FROM loom.attempts WHERE instance_id=$1 AND pool_name=decode('67656e65726174696f6e','hex') AND (pool_pending OR pool_held) ORDER BY attempt_id LIMIT 32",
       "attempts_pool_active"}
    ] do
  {:ok, _, plan} = q.("EXPLAIN " <> sql, [instance])
  true = String.contains?(Enum.map_join(plan, "\n", &elem(&1, 0)), index)
end

:epgsql.close(conn)

IO.puts(
  "schema 9 -> 14: rollback, inline/split backfill, unknown host atoms, unchanged payloads and indexes passed"
)
