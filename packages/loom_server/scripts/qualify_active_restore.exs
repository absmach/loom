# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Four cold VMs and a real rollback of only the engine database. The receiver,
# provider ledger and retirement authority live in the independent database.
defmodule S6Restore do
  def authorize(_, _, _, _), do: :allow
  def execute(_, _), do: raise("remote only")

  def context(app),
    do: %{
      schema_version: 1,
      scope: %{application: app, tenant: "account", resource: "runs"},
      actor: %{id: "operator", authority_ref: "fixture"}
    }

  def command(id) do
    d = Loom.Testing.fixture()

    %{
      schema_version: 1,
      command_id: id,
      host_run_id: id,
      input: %{},
      definition: %{
        d
        | steps: [hd(d.steps)],
          limits: %{d.limits | max_cost_microunits: 100, max_duration_ms: 300_000}
      }
    }
  end

  def sql(pool, statement, args \\ []) do
    {:ok, result} =
      :loom_pg_host_tx.run(pool, fn tx -> :loom_pg_host_tx.query(tx, statement, args) end)

    result
  end

  def begin_work(i, app, name) do
    c = context(app)
    {:ok, %{workflow_id: id}} = Loom.submit(i, c, command(name))

    attempt =
      Enum.reduce_while(1..500, nil, fn _, _ ->
        case Loom.Workers.pending(i, c, %{workflow_id: id}) do
          {:ok, %{attempts: [a]}} ->
            {:halt, a.attempt_id}

          _ ->
            Process.sleep(10)
            {:cont, nil}
        end
      end) || raise("no attempt")

    identity = %{workflow_id: id, attempt_id: attempt, claim_id: name}
    {:ok, _} = Loom.Workers.claim(i, c, identity)
    {:ok, _} = Loom.Workers.start(i, c, identity)

    {:ok, _} =
      Loom.Workers.reserve_usage(
        i,
        c,
        Map.merge(identity, %{call_id: name, max_tokens: 10, max_microunits: 10})
      )

    identity
  end

  def complete(i, p, app, identity, cost) do
    name = identity.claim_id

    {:ok, 1} =
      sql(p, "INSERT INTO public.s5_effects VALUES($1,$2,$3,$4,$4,1)", [
        name,
        app,
        identity.attempt_id,
        cost
      ])

    {:ok, _} =
      Loom.Workers.capture_usage(
        i,
        context(app),
        Map.merge(identity, %{call_id: name, microunits: cost, tokens: cost, receipt_ref: name})
      )

    {:ok, _} =
      Loom.Workers.complete(
        i,
        context(app),
        Map.merge(identity, %{outcome: :completed, output: %{}, receipt_ref: name})
      )

    {:ok, result} = Loom.Testing.await_status(i, context(app), identity.workflow_id, :completed)
    result
  end

  def archive(i, c, id, revision) do
    cmd = %{command_id: "archive-" <> id, workflow_id: id, expected_revision: revision}
    {:ok, m} = Loom.Lifecycle.archive_prepare(i, c, cmd)

    {:ok, _} =
      Loom.Lifecycle.archive_prune(
        i,
        c,
        Map.merge(cmd, %{command_id: "prune-" <> id, manifest_digest: m.manifest_digest})
      )
  end

  def verify_workflow_recovery("s6-active", 2, workflow, "active-proof", %{pool: p, table: t}) do
    [{^workflow, preview}] = :ets.lookup(t, workflow)
    [attempt] = preview.attempts

    {:ok, _, [{3, 3, 1}]} =
      sql(
        p,
        "SELECT units,tokens,writes FROM public.s5_effects WHERE call_id='s6-active-call' AND attempt_id=$1",
        [attempt.attempt_id]
      )

    {:ok, _, [{3, :null}]} =
      sql(p, "SELECT fence,holder FROM public.s5_resource WHERE id='s6-resource'")

    {:ok,
     %{
       receipt_ref: "active-proof",
       external_writers_fenced: true,
       sessions_stopped: true,
       counter_floor: 1_000_000,
       workflow_digest: preview.workflow_digest,
       attempts: [
         %{
           attempt_id: attempt.attempt_id,
           digest: attempt.digest,
           outcome: :completed,
           microunits: 3,
           calls: [
             %{call_id: "s6-active-call", microunits: 3, tokens: 3, receipt_ref: "s6-active-call"}
           ]
         }
       ]
     }}
  end

  def verify_workflow_recovery(_, _, _, _, _), do: {:error, :missing}

  def verify_recovery("s6-active", 2, "global-proof", %{pool: p}) do
    {:ok, _, [{2, 2, 5}]} =
      sql(
        p,
        "SELECT count(*),sum(writes)::bigint,sum(units)::bigint FROM public.s5_effects WHERE app IN ('s6-a','s6-b')"
      )

    {:ok, _, [{3, :null}]} =
      sql(p, "SELECT fence,holder FROM public.s5_resource WHERE id='s6-resource'")

    {:ok,
     %{
       receipt_ref: "global-proof",
       external_writers_fenced: true,
       sessions_stopped: true,
       missing_interval_reconciled: true,
       counter_floor: 1_000_000,
       minimum_microunits: 5,
       usage_rows: [],
       lease_floors: [%{scope: context("s6-b").scope, resource_id: "s6-resource", fence: 3}]
     }}
  end
end

[phase, directory] = System.argv()

config = %{
  host: "127.0.0.1",
  port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
  database: "loom_pg_server",
  username: "loom_runtime",
  password: System.fetch_env!("LOOM_PG_TEST_RUNTIME_PASSWORD"),
  tls: :local
}

{:ok, pool} = Loom.Postgres.start_pool(:s6_engine, config)

{:ok, authority} =
  Loom.Postgres.start_pool(:s6_authority, %{config | database: "loom_s5_authority"})

table = :ets.new(:proof, [:public])

recovery = %{
  module: :loom_recovery_pg,
  options: %{
    pool: authority,
    verifier: S6Restore,
    verifier_options: %{pool: authority, table: table}
  }
}

if phase == "seed",
  do: {:ok, _} = Loom.RecoveryAuthority.initialize("s6-active", 100, recovery.options)

{:ok, instance} =
  Loom.start_link(
    id: "s6-active",
    storage: {:postgres, pool},
    recovery: recovery,
    archive: %{
      module: :loom_archive_files,
      options: %{directory: Path.join(directory, "active-archives")}
    },
    budget_microunits: 1000,
    authorization: %{module: S6Restore, options: %{}},
    operations: %{
      {"fixture.draft", "1"} => %{
        module: S6Restore,
        options: %{},
        effect: :billable,
        dispatch: :remote,
        reserve_microunits: 10
      }
    }
  )

a = S6Restore.context("s6-a")
b = S6Restore.context("s6-b")
file = Path.join(directory, "active-state.json")
load = fn -> file |> File.read!() |> Jason.decode!() end

case phase do
  "seed" ->
    for c <- [a, b],
        do:
          {:ok, _} =
            Loom.Lifecycle.policy_set(instance, c, %{
              command_id: "policy",
              expected_revision: 0,
              min_age_ms: 0,
              max_workflows: 100,
              max_hot_workflows: 100,
              max_history_rows: 100,
              max_lifecycle_rows: 1000
            })

    first = S6Restore.begin_work(instance, "s6-a", "s6-first")
    done = S6Restore.complete(instance, authority, "s6-a", first, 2)
    S6Restore.archive(instance, a, first.workflow_id, done.revision)
    active = S6Restore.begin_work(instance, "s6-b", "s6-active-call")

    {:ok, 1} =
      S6Restore.sql(authority, "INSERT INTO public.s5_resource VALUES('s6-resource',1,'old',0)")

    File.write!(file, Jason.encode!(%{first: first, active: active}))

  "advance" ->
    state = load.()

    {:ok, 1} =
      S6Restore.sql(
        authority,
        "INSERT INTO public.s5_effects VALUES('s6-active-call','s6-b',$1,3,3,1)",
        [state["active"]["attempt_id"]]
      )

    {:ok, _} = Loom.Lifecycle.scope_retire(instance, a, %{command_id: "retire"})

    {:ok, %{remaining: 0}} =
      Loom.Lifecycle.scope_expire(instance, a, %{command_id: "expire", limit: 8})

    {:ok, _} =
      Loom.Lifecycle.restore_begin(instance, b, %{command_id: "close", expected_epoch: 1})

    {:ok, 1} =
      S6Restore.sql(
        authority,
        "UPDATE public.s5_resource SET fence=3,holder=NULL WHERE id='s6-resource'"
      )

  "reconcile" ->
    id = load.()["active"]["workflow_id"]
    {:ok, %{state: :retired}} = Loom.Lifecycle.scope_status(instance, a, %{})
    {:error, _} = Loom.submit(instance, a, S6Restore.command("s6-first"))

    {:ok, 0} =
      S6Restore.sql(
        authority,
        "UPDATE public.s5_resource SET writes=writes+1 WHERE id='s6-resource' AND fence=1 AND holder='old'"
      )

    global = %{command_id: "reconcile", expected_epoch: 2, receipt_ref: "global-proof"}

    {:error, %{code: :recovery_unresolved}} =
      Loom.Lifecycle.restore_reconcile(instance, b, global)

    {:ok, preview} = Loom.Lifecycle.restore_preview(instance, b, %{workflow_id: id})
    :ets.insert(table, {id, preview})

    settle = %{
      command_id: "settle",
      expected_epoch: 2,
      expected_revision: preview.revision,
      workflow_id: id,
      receipt_ref: "active-proof"
    }

    {:ok, receipt} = Loom.Lifecycle.restore_settle(instance, b, settle)
    {:ok, ^receipt} = Loom.Lifecycle.restore_settle(instance, b, settle)

    {:ok, %{remaining: 0}} =
      Loom.Lifecycle.scope_expire(instance, a, %{command_id: "expire-after-rollback", limit: 8})

    {:ok, _} = Loom.Lifecycle.restore_reconcile(instance, b, global)

  "reopen" ->
    {:ok, _} =
      Loom.Lifecycle.restore_open(instance, b, %{
        command_id: "reopen",
        expected_epoch: 2,
        receipt_ref: "global-proof"
      })

    {:error, %{code: :namespace_retired}} =
      Loom.submit(instance, a, S6Restore.command("s6-first"))

    {:ok, %{usage: %{total_microunits: 2}}} = Loom.Lifecycle.status(instance, a, %{})

    {:ok, %{usage: %{total_microunits: 3, held_attempts: 0}}} =
      Loom.Lifecycle.status(instance, b, %{})

    state = load.()

    {:ok, _} =
      Loom.Lifecycle.archive_read(instance, a, %{workflow_id: state["first"]["workflow_id"]})

    identity = Map.new(state["active"], fn {k, v} -> {String.to_existing_atom(k), v} end)

    {:error, %{code: :recovery_settled}} =
      Loom.Workers.complete(
        instance,
        b,
        Map.merge(identity, %{outcome: :completed, output: %{}, receipt_ref: "late"})
      )

    fresh = S6Restore.begin_work(instance, "s6-b", "s6-fresh")
    true = fresh.attempt_id |> String.replace("execution-", "") |> String.to_integer() > 1_000_000
    S6Restore.complete(instance, authority, "s6-b", fresh, 1)

    File.write!(
      Path.join(directory, "restore-result.json"),
      Jason.encode!(%{
        result: "passed",
        server_vms: 4,
        applications: 2,
        active_checkpoint: true,
        physical_rollback: true,
        retired_namespace_survived_rollback: true,
        external_effects: 3,
        stale_writer_rejected: true,
        late_completion_rejected: true,
        counter_advanced: true
      })
    )
end

IO.puts("S6 active restore #{phase}: passed")
System.halt(0)
