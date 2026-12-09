# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Four independent VMs. The Python runner dumps/restores only the engine database.
defmodule S5RestoreFixture do
  def authorize(_, _, _, _), do: :allow
  def execute(_, _), do: raise("remote-only fixture")

  def context(app),
    do: %{
      schema_version: 1,
      scope: %{application: app, tenant: "account", resource: "runs"},
      actor: %{id: "fixture", authority_ref: "fixture"}
    }

  def command(name) do
    fixture = Loom.Testing.fixture()

    fixture = %{
      fixture
      | steps: [hd(fixture.steps)],
        limits: %{fixture.limits | max_cost_microunits: 100, max_duration_ms: 300_000}
    }

    %{
      schema_version: 1,
      definition: fixture,
      command_id: name,
      host_run_id: name,
      input: %{"payload" => "retained"}
    }
  end

  def sql(pool, sql, args) do
    {:ok, result} = :loom_pg_host_tx.run(pool, fn tx -> :loom_pg_host_tx.query(tx, sql, args) end)
    result
  end

  def finish(instance, pool, app, name, amount) do
    c = context(app)
    {:ok, %{workflow_id: id}} = Loom.submit(instance, c, command(name))

    attempt =
      Enum.reduce_while(1..500, nil, fn _, _ ->
        case Loom.Workers.pending(instance, c, %{workflow_id: id}) do
          {:ok, %{attempts: [a]}} ->
            {:halt, a.attempt_id}

          _ ->
            Process.sleep(10)
            {:cont, nil}
        end
      end) || raise("missing dispatch")

    identity = %{workflow_id: id, attempt_id: attempt, claim_id: name}
    {:ok, _} = Loom.Workers.claim(instance, c, identity)
    {:ok, _} = Loom.Workers.start(instance, c, identity)
    call_id = "call-#{app}-#{name}"

    {:ok, _} =
      Loom.Workers.reserve_usage(
        instance,
        c,
        Map.merge(identity, %{call_id: call_id, max_tokens: 10, max_microunits: 10})
      )

    {:ok, 1} =
      sql(
        pool,
        "INSERT INTO public.s5_effects(call_id,app,attempt_id,units,tokens,writes) VALUES($1,$2,$3,$4,$4,1)",
        [call_id, app, attempt, amount]
      )

    {:ok, _} =
      Loom.Workers.capture_usage(
        instance,
        c,
        Map.merge(identity, %{
          call_id: call_id,
          tokens: amount,
          microunits: amount,
          receipt_ref: "provider-" <> call_id
        })
      )

    {:ok, _} =
      Loom.Workers.complete(
        instance,
        c,
        Map.merge(identity, %{
          outcome: :completed,
          output: %{"effect" => name},
          receipt_ref: "effect-" <> call_id
        })
      )

    {:ok, snapshot} = Loom.Testing.await_status(instance, c, id, :completed)
    %{identity: identity, revision: snapshot.revision, call_id: call_id}
  end

  def verify_recovery("s5-controlled-restore", 2, "verified-independent-evidence", %{pool: pool}) do
    {:ok, _, [{3, :null, _}]} =
      sql(pool, "SELECT fence,holder,writes FROM public.s5_resource WHERE id='resource'", [])

    {:ok, _, rows} =
      sql(
        pool,
        "SELECT call_id,app,attempt_id,units,tokens,writes FROM public.s5_effects ORDER BY call_id",
        []
      )

    true = Enum.all?(rows, fn {_, _, _, _, _, writes} -> writes == 1 end)

    floor =
      rows
      |> Enum.map(fn {_, _, "execution-" <> n, _, _, _} -> String.to_integer(n) end)
      |> Enum.max()

    usage =
      for {id, app, _, units, tokens, _} <- rows,
          do:
            Map.merge(
              context(app).scope |> then(&%{scope: &1}),
              %{
                call_id: id,
                source: "fixture-provider",
                unit_version: "microunits-v1",
                microunits: units,
                tokens: tokens,
                receipt_ref: "provider-" <> id
              }
            )

    {:ok,
     %{
       receipt_ref: "verified-independent-evidence",
       external_writers_fenced: true,
       sessions_stopped: true,
       missing_interval_reconciled: true,
       counter_floor: floor,
       minimum_microunits: Enum.sum(Enum.map(rows, &elem(&1, 3))),
       usage_rows: usage,
       lease_floors: [%{scope: context("a").scope, resource_id: "resource", fence: 3}]
     }}
  end

  def verify_recovery(_, _, _, _), do: {:error, :evidence_missing}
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

{:ok, pool} = Loom.Postgres.start_pool(:s5_engine, config)

{:ok, authority} =
  Loom.Postgres.start_pool(:s5_authority, %{config | database: "loom_s5_authority"})

recovery = %{
  module: :loom_recovery_pg,
  options: %{pool: authority, verifier: S5RestoreFixture, verifier_options: %{pool: authority}}
}

if phase == "seed",
  do: {:ok, _} = Loom.RecoveryAuthority.initialize("s5-controlled-restore", 100, recovery.options)

{:ok, instance} =
  Loom.start_link(
    id: "s5-controlled-restore",
    storage: {:postgres, pool},
    recovery: recovery,
    archive: %{
      module: :loom_archive_files,
      options: %{directory: Path.join(directory, "archives")}
    },
    budget_microunits: 1000,
    authorization: %{module: S5RestoreFixture, options: %{}},
    operations: %{
      {"fixture.draft", "1"} => %{
        module: S5RestoreFixture,
        options: %{},
        effect: :billable,
        dispatch: :remote,
        reserve_microunits: 10
      }
    }
  )

a = S5RestoreFixture.context("a")
b = S5RestoreFixture.context("b")
state_file = Path.join(directory, "restore-state.json")
load = fn -> state_file |> File.read!() |> Jason.decode!() end

case phase do
  "seed" ->
    for c <- [a, b] do
      {:ok, _} =
        Loom.Lifecycle.policy_set(instance, c, %{
          command_id: "retention",
          expected_revision: 0,
          min_age_ms: 0,
          max_workflows: 100,
          max_hot_workflows: 10,
          max_history_rows: 100,
          max_lifecycle_rows: 1000
        })
    end

    first = S5RestoreFixture.finish(instance, authority, "a", "baseline", 3)
    second = S5RestoreFixture.finish(instance, authority, "b", "baseline", 2)

    prepare = %{
      command_id: "prepare",
      workflow_id: first.identity.workflow_id,
      expected_revision: first.revision
    }

    {:ok, manifest} = Loom.Lifecycle.archive_prepare(instance, a, prepare)

    {:ok, _} =
      Loom.Lifecycle.archive_prune(
        instance,
        a,
        Map.merge(prepare, %{command_id: "prune", manifest_digest: manifest.manifest_digest})
      )

    {:ok, _} =
      Loom.Leases.prepare(instance, a, %{
        resource_id: "resource",
        command_id: "old-grant",
        expected_fence: 0,
        holder_id: "old",
        ttl_ms: 300_000
      })

    {:ok, 1} =
      S5RestoreFixture.sql(
        authority,
        "INSERT INTO public.s5_resource(id,fence,holder,writes) VALUES('resource',1,'old',0)",
        []
      )

    {:ok, _} =
      Loom.Leases.activate(instance, a, %{
        resource_id: "resource",
        command_id: "old-active",
        expected_fence: 1,
        receipt_ref: "old-receiver"
      })

    {:ok, _} =
      Loom.Lifecycle.import_open(instance, b, %{
        command_id: "open-history",
        batch_id: "history",
        source: "historical",
        unit_version: "microunits-v1",
        expected_rows: 2
      })

    {:ok, _} =
      Loom.Lifecycle.import_chunk(instance, b, %{
        command_id: "first-chunk",
        batch_id: "history",
        chunk_id: "1",
        rows: [%{call_id: "historical-1", microunits: 4, tokens: 4, receipt_ref: "historical-1"}]
      })

    File.write!(state_file, Jason.encode!(%{first: first, second: second}))

  "advance" ->
    newer = S5RestoreFixture.finish(instance, authority, "a", "after-checkpoint", 5)

    {:ok, _} =
      Loom.Leases.prepare(instance, a, %{
        resource_id: "resource",
        command_id: "new-grant",
        expected_fence: 1,
        holder_id: "new",
        ttl_ms: 300_000
      })

    {:ok, 1} =
      S5RestoreFixture.sql(
        authority,
        "UPDATE public.s5_resource SET fence=2,holder='new' WHERE id='resource' AND fence=1",
        []
      )

    {:ok, _} =
      Loom.Leases.activate(instance, a, %{
        resource_id: "resource",
        command_id: "new-active",
        expected_fence: 2,
        receipt_ref: "new-receiver"
      })

    begin = %{command_id: "restore", expected_epoch: 1}
    {:ok, %{epoch: 2, state: :closed} = reply} = Loom.Lifecycle.restore_begin(instance, a, begin)
    {:ok, ^reply} = Loom.Lifecycle.restore_begin(instance, a, begin)

    {:error, %{code: :recovery_required}} =
      Loom.submit(instance, b, S5RestoreFixture.command("closed"))

    {:ok, 1} =
      S5RestoreFixture.sql(
        authority,
        "UPDATE public.s5_resource SET fence=3,holder=NULL WHERE id='resource' AND fence=2",
        []
      )

    File.write!(state_file, Jason.encode!(Map.put(load.(), "newer", newer)))

  "reconcile" ->
    {:ok, %{epoch: 2, state: :closed, local_epoch: 1}} =
      Loom.Lifecycle.restore_status(instance, a, %{})

    {:error, %{code: :recovery_required}} =
      Loom.submit(instance, a, S5RestoreFixture.command("after-checkpoint"))

    {:error, %{code: :recovery_required}} =
      Loom.Leases.prepare(instance, a, %{
        resource_id: "resource",
        command_id: "unsafe",
        expected_fence: 1,
        holder_id: "old",
        ttl_ms: 1000
      })

    {:ok, 0} =
      S5RestoreFixture.sql(
        authority,
        "UPDATE public.s5_resource SET writes=writes+1 WHERE id='resource' AND fence=1 AND holder='old'",
        []
      )

    reconcile = %{
      command_id: "reconcile",
      expected_epoch: 2,
      receipt_ref: "verified-independent-evidence"
    }

    {:error, %{code: :invalid_recovery_evidence}} =
      Loom.Lifecycle.restore_reconcile(instance, a, %{
        reconcile
        | command_id: "bad",
          receipt_ref: "invented"
      })

    {:ok, %{restart_required: true}} = Loom.Lifecycle.restore_reconcile(instance, a, reconcile)

    {:error, %{code: :recovery_restart_required}} =
      Loom.Lifecycle.restore_open(instance, a, %{reconcile | command_id: "open"})

  "reopen" ->
    reopen = %{
      command_id: "open",
      expected_epoch: 2,
      receipt_ref: "verified-independent-evidence"
    }

    {:ok, %{state: :open, epoch: 2} = receipt} = Loom.Lifecycle.restore_open(instance, a, reopen)
    {:ok, ^receipt} = Loom.Lifecycle.restore_open(instance, a, reopen)

    {:error, %{code: :recovery_required}} =
      Loom.submit(instance, a, S5RestoreFixture.command("after-checkpoint"))

    baseline = load.()["first"]["identity"]["workflow_id"]

    {:ok, %{workflow_id: ^baseline}} =
      Loom.submit(instance, a, S5RestoreFixture.command("baseline"))

    {:ok, %{snapshot: %{status: :completed}}} =
      Loom.Lifecycle.archive_read(instance, a, %{workflow_id: baseline})

    {:error, %{code: :not_found}} =
      Loom.Lifecycle.archive_read(instance, b, %{workflow_id: baseline})

    {:ok, %{fence: 3, state: :released}} =
      Loom.Leases.get(instance, a, %{resource_id: "resource"})

    {:ok, %{fence: 4}} =
      Loom.Leases.prepare(instance, a, %{
        resource_id: "resource",
        command_id: "fresh-grant",
        expected_fence: 3,
        holder_id: "fresh",
        ttl_ms: 1000
      })

    {:ok, _} =
      Loom.Lifecycle.import_chunk(instance, b, %{
        command_id: "second-chunk",
        batch_id: "history",
        chunk_id: "2",
        rows: [%{call_id: "historical-2", microunits: 6, tokens: 6, receipt_ref: "historical-2"}]
      })

    {:ok, %{complete: true, digest: digest}} =
      Loom.Lifecycle.import_preview(instance, b, %{batch_id: "history"})

    activate = %{command_id: "activate-history", batch_id: "history", digest: digest}
    {:ok, activated} = Loom.Lifecycle.import_activate(instance, b, activate)
    {:ok, ^activated} = Loom.Lifecycle.import_activate(instance, b, activate)
    fresh = S5RestoreFixture.finish(instance, authority, "b", "fresh", 1)

    old_counter =
      load.()["newer"]["identity"]["attempt_id"]
      |> String.replace("execution-", "")
      |> String.to_integer()

    new_counter =
      fresh.identity.attempt_id |> String.replace("execution-", "") |> String.to_integer()

    true = new_counter > old_counter

    {:ok, _, [{4, 4}]} =
      S5RestoreFixture.sql(
        authority,
        "SELECT count(*),sum(writes)::bigint FROM public.s5_effects",
        []
      )

    {:ok, %{accounting: %{microunits: 5, rows: 1}, usage: %{total_microunits: 8}}} =
      Loom.Lifecycle.status(instance, a, %{})

    {:ok, %{accounting: %{microunits: 10, rows: 2}, usage: %{total_microunits: 13}}} =
      Loom.Lifecycle.status(instance, b, %{})

    {:ok, budget} = Loom.budget(instance, a)

    {:ok, %{epoch: 3, state: :closed}} =
      Loom.Lifecycle.restore_begin(instance, a, %{command_id: "close-again", expected_epoch: 2})

    {:ok, ^receipt} = Loom.Lifecycle.restore_open(instance, a, reopen)
    {:ok, %{epoch: 3, state: :closed}} = Loom.Lifecycle.restore_status(instance, a, %{})

    {:error, %{code: :recovery_required}} =
      Loom.submit(instance, b, S5RestoreFixture.command("still-closed"))

    File.write!(
      Path.join(directory, "restore-result.json"),
      Jason.encode!(%{
        result: "passed",
        server_vms: 4,
        applications: 2,
        external_effects: 4,
        external_writes: 4,
        historical_units: 15,
        counter_advanced: true,
        stale_writer_rejected: true,
        missing_submission_replay_blocked: true,
        budget: budget
      })
    )
end

IO.puts("S5 controlled restore #{phase}: passed")
System.halt(0)
