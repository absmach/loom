# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.ServiceLifecycleTest do
  use ExUnit.Case, async: false
  alias Loom.Client.{Lifecycle, Worker, Service}
  @moduletag :s6_postgres

  defmodule Proof do
    def authorize(action, _, _, %{table: t}),
      do: if(:ets.member(t, {:deny, action}), do: :deny, else: :allow)

    def execute(_, _), do: raise("remote only")
    def verify_workflow_recovery(_, _, _, ref, %{table: t}), do: lookup(t, ref)
    def verify_recovery(_, _, ref, %{table: t}), do: lookup(t, ref)

    defp lookup(t, ref) do
      case :ets.lookup(t, ref) do
        [{^ref, proof}] -> {:ok, proof}
        _ -> {:error, :missing}
      end
    end
  end

  setup do
    config = %{
      host: "127.0.0.1",
      port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
      database: "loom_s5_authority",
      username: "loom_runtime",
      password: System.fetch_env!("LOOM_PG_TEST_RUNTIME_PASSWORD"),
      tls: :local
    }

    {:ok, authority} = Loom.Postgres.start_pool(:s6_authority_test, config)
    table = :ets.new(:s6_proofs, [:public])
    root = Path.join(System.tmp_dir!(), "loom-s6-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    file = Path.join(root, "credentials.json")
    tokens = Map.new(~w(app worker op account other), &{&1, String.duplicate(&1, 24)})
    rows = Enum.map(tokens, fn {role, token} -> credential(role, token) end)
    write_credentials(file, rows)
    id = "s6-#{System.unique_integer([:positive])}"

    recovery = %{
      module: :loom_recovery_pg,
      options: %{pool: authority, verifier: Proof, verifier_options: %{table: table}}
    }

    {:ok, _} = Loom.RecoveryAuthority.initialize(id, 1000, recovery.options)
    fixture = Loom.Testing.fixture()

    fixture = %{
      fixture
      | name: "s6",
        steps: [hd(fixture.steps)],
        limits: %{fixture.limits | max_cost_microunits: 100, max_duration_ms: 300_000}
    }

    options = [
      id: id,
      name: __MODULE__.Instance,
      storage: Loom.ServerTestStorage.storage(),
      recovery: recovery,
      archive: %{module: :loom_archive_files, options: %{directory: Path.join(root, "archive")}},
      authorization: %{module: Proof, options: %{table: table}},
      budget_microunits: 10000,
      operations: %{
        {"fixture.draft", "1"} => %{
          module: Proof,
          options: %{},
          effect: :billable,
          dispatch: :remote,
          reserve_microunits: 10
        }
      }
    ]

    start_supervised!({Loom, options}, id: :engine)

    server =
      start_supervised!(
        {Loom.Server,
         instance: __MODULE__.Instance,
         workflows: %{{"s6", "1"} => fixture},
         http: [port: 0],
         authenticate: Loom.Server.Credentials.resolver(file)}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    clients =
      Map.new(tokens, fn {role, token} ->
        {role, %{url: "http://127.0.0.1:#{port}", token: token}}
      end)

    policy = %{
      "command_id" => "policy",
      "expected_revision" => 0,
      "min_age_ms" => 0,
      "max_workflows" => 1000,
      "max_hot_workflows" => 1000,
      "max_history_rows" => 5000,
      "max_lifecycle_rows" => 20000
    }

    {:ok, _} = Lifecycle.policy_set(clients["op"], policy)

    on_exit(fn ->
      Loom.Postgres.stop_pool(authority)
      File.rm_rf!(root)
    end)

    %{
      clients: clients,
      options: options,
      table: table,
      root: root,
      credential_file: file,
      rows: rows,
      id: id,
      authority: authority
    }
  end

  test "credential rotation and durable admission drain preserve already accepted work", c do
    assert {:ok, %{"ready" => true}} = Service.ready(c.clients["op"])
    {id, identity} = started(c, "accepted")
    cmd = %{"command_id" => "drain", "expected_revision" => 0, "state" => "draining"}

    assert {:ok, %{"state" => "draining"} = receipt} =
             Lifecycle.service_configure(c.clients["op"], cmd)

    assert {:ok, ^receipt} = Lifecycle.service_configure(c.clients["op"], cmd)
    assert {:error, %{status: 503}} = Service.ready(c.clients["app"])
    assert {:ok, %{"live" => true}} = Service.live(c.clients["app"])
    assert {:error, %{status: 409}} = Loom.Client.submit(c.clients["app"], submission("blocked"))
    complete(c, id, identity)
    restart(c)
    assert {:ok, %{"state" => "draining"}} = Lifecycle.service_status(c.clients["op"], %{})

    assert {:ok, _} =
             Lifecycle.service_configure(c.clients["op"], %{
               cmd
               | "command_id" => "open",
                 "expected_revision" => 1,
                 "state" => "open"
             })

    fresh = String.duplicate("new-app", 8)
    rows = Enum.reject(c.rows, &(&1["actor"]["id"] == "app")) ++ [credential("app", fresh)]
    write_credentials(c.credential_file, rows)
    assert {:error, %{status: 401}} = Loom.Client.capabilities(c.clients["app"])
    assert {:ok, _} = Loom.Client.capabilities(%{c.clients["app"] | token: fresh})
    File.write!(c.credential_file, "invalid")
    assert {:error, %{status: 401}} = Loom.Client.capabilities(%{c.clients["app"] | token: fresh})
  end

  test "active checkpoint settles only verified attempts and rejects stale worker mutation", c do
    {id, identity} = started(c, "interrupted")

    call =
      Map.merge(identity, %{
        "call_id" => "provider-call",
        "max_tokens" => 10,
        "max_microunits" => 10
      })

    assert {:ok, _} = Worker.reserve_usage(c.clients["worker"], call)

    assert {:ok, _} =
             Lifecycle.restore_begin(c.clients["op"], %{
               "command_id" => "close",
               "expected_epoch" => 1
             })

    restart(c)
    assert {:ok, preview} = Lifecycle.restore_preview(c.clients["op"], %{"workflow_id" => id})
    row = %{call_id: "provider-call", microunits: 3, tokens: 2, receipt_ref: "provider-proof"}

    reports =
      Enum.map(
        preview["attempts"],
        &%{
          attempt_id: &1["attempt_id"],
          digest: &1["digest"],
          outcome: :completed,
          microunits: 3,
          calls: [row]
        }
      )

    proof = %{
      receipt_ref: "verified",
      external_writers_fenced: true,
      sessions_stopped: true,
      workflow_digest: preview["workflow_digest"],
      counter_floor: 1_000_000,
      attempts: reports
    }

    command = %{
      "command_id" => "settle",
      "expected_epoch" => 2,
      "workflow_id" => id,
      "expected_revision" => preview["revision"],
      "receipt_ref" => "verified"
    }

    assert {:error, %{status: 409}} = Lifecycle.restore_settle(c.clients["op"], command)
    :ets.insert(c.table, {"verified", %{proof | workflow_digest: String.duplicate("0", 64)}})
    assert {:error, %{status: 409}} = Lifecycle.restore_settle(c.clients["op"], command)
    :ets.insert(c.table, {"verified", proof})

    assert {:ok, %{"status" => "cancelled"} = receipt} =
             Lifecycle.restore_settle(c.clients["op"], command)

    assert {:ok, ^receipt} = Lifecycle.restore_settle(c.clients["op"], command)

    assert {:error, %{status: 409}} =
             Worker.complete(
               c.clients["worker"],
               Map.merge(identity, %{
                 "outcome" => "completed",
                 "output" => %{},
                 "receipt_ref" => "late"
               })
             )

    :ets.insert(
      c.table,
      {"global-proof",
       %{
         receipt_ref: "global-proof",
         external_writers_fenced: true,
         sessions_stopped: true,
         missing_interval_reconciled: true,
         counter_floor: 1_000_000,
         minimum_microunits: 3,
         lease_floors: [],
         usage_rows: []
       }}
    )

    reconcile = %{
      "command_id" => "reconcile",
      "expected_epoch" => 2,
      "receipt_ref" => "global-proof"
    }

    assert {:ok, _} = Lifecycle.restore_reconcile(c.clients["op"], reconcile)

    assert {:error, %{status: 409}} =
             Lifecycle.restore_open(c.clients["op"], %{reconcile | "command_id" => "reopen"})

    restart(c)

    assert {:ok, _} =
             Lifecycle.restore_open(c.clients["op"], %{reconcile | "command_id" => "reopen"})

    assert {:ok, %{"usage" => %{"total_microunits" => 3, "held_attempts" => 0}}} =
             Lifecycle.status(c.clients["op"], %{})

    assert {:ok, _} = Loom.Client.submit(c.clients["app"], submission("after-recovery"))
  end

  test "retirement expires identities without erasing charges or allowing scope reuse", c do
    {id, identity} = started(c, "retire")

    call =
      Map.merge(identity, %{"call_id" => "canonical", "max_tokens" => 10, "max_microunits" => 10})

    assert {:ok, _} = Worker.reserve_usage(c.clients["worker"], call)

    assert {:ok, _} =
             Worker.capture_usage(
               c.clients["worker"],
               Map.merge(identity, %{
                 "call_id" => "canonical",
                 "tokens" => 2,
                 "microunits" => 3,
                 "receipt_ref" => "original"
               })
             )

    complete(c, id, identity)
    archive(c, id)
    assert {:ok, _} = Lifecycle.scope_retire(c.clients["op"], %{"command_id" => "retire-scope"})
    assert {:error, %{status: 409}} = Loom.Client.submit(c.clients["app"], submission("retire"))
    cmd = %{"command_id" => "expire", "limit" => 8}

    assert {:ok, %{"remaining" => 0, "workflow_ids" => [^id]} = result} =
             Lifecycle.scope_expire(c.clients["op"], cmd)

    assert {:ok, ^result} = Lifecycle.scope_expire(c.clients["op"], cmd)

    assert {:ok, %{"storage" => %{"workflows" => 0}, "usage" => %{"total_microunits" => 3}}} =
             Lifecycle.status(c.clients["op"], %{})

    assert {:ok, %{"state" => "expired", "snapshot" => %{"workflow_id" => ^id}}} =
             Lifecycle.archive_read(c.clients["app"], %{"workflow_id" => id})

    assert {:ok, %{"entries" => history}} =
             Lifecycle.history_list(c.clients["account"], %{"after_id" => "", "limit" => 32})

    assert Enum.any?(
             history,
             &(&1["call_id"] == "canonical" and &1["accounting_included"] == false)
           )

    restart(c)

    assert {:error, %{status: 409}} =
             Loom.Client.submit(c.clients["app"], submission("fresh-id-old-scope"))

    assert {:ok, _} = Loom.Client.submit(c.clients["other"], submission("other-scope"))
  end

  test "GC removes reviewed orphans while retaining every live archive object", c do
    {id, identity} = started(c, "archive-gc")
    complete(c, id, identity)
    archive(c, id)
    dir = Path.join(c.root, "archive")
    bytes = "orphaned-publication"
    hash = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    :ok = :loom_archive_files.put(hash, bytes, %{directory: dir, instance_id: c.id})

    for name <- File.ls!(dir),
        name != ".loom-owner",
        do: File.touch!(Path.join(dir, name), System.os_time(:second) - 7200)

    query = %{"after_id" => "", "limit" => 32, "min_age_ms" => 3_600_000}

    assert {:ok, %{"candidates" => [%{"object" => ^hash}]} = preview} =
             Lifecycle.archive_gc_preview(c.clients["op"], query)

    command = Map.merge(query, %{"command_id" => "gc", "digest" => preview["digest"]})

    assert {:ok, %{"deleted" => 1} = result} =
             Lifecycle.archive_gc_prune(c.clients["op"], command)

    assert {:ok, ^result} = Lifecycle.archive_gc_prune(c.clients["op"], command)
    refute File.exists?(Path.join(dir, hash))
    assert {:ok, _} = Lifecycle.archive_read(c.clients["app"], %{"workflow_id" => id})
  end

  test "GC resumes a committed plan after partial deletion and retains live archives", c do
    {id, identity} = started(c, "gc-retry")
    complete(c, id, identity)
    archive(c, id)
    dir = Path.join(c.root, "archive")

    hashes =
      for bytes <- ["orphan-one", "orphan-two"] do
        hash = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
        :ok = :loom_archive_files.put(hash, bytes, %{directory: dir, instance_id: c.id})
        File.touch!(Path.join(dir, hash), System.os_time(:second) - 7200)
        hash
      end

    query = %{after_id: "", limit: 32, min_age_ms: 3_600_000}
    options = :loom_instance.options(__MODULE__.Instance)
    {:ok, plan} = :loom_archive_gc.run(:archive_gc_preview, options, context("op"), query)
    assert length(plan.candidates) == 2
    store = :loom_services.store(options)
    :loom_store_lifecycle.put(store, context("op").scope, :gc_intent, "interrupted", plan)
    File.rm!(Path.join(dir, hd(hashes)))
    cmd = Map.merge(query, %{command_id: "interrupted", digest: plan.digest})
    File.write!(Path.join(dir, ".loom-owner"), "another-instance")
    assert {:error, _} = Lifecycle.archive_gc_prune(c.clients["op"], cmd)
    assert File.exists?(Path.join(dir, List.last(hashes)))
    File.write!(Path.join(dir, ".loom-owner"), c.id)
    assert {:ok, %{"deleted" => 2}} = Lifecycle.archive_gc_prune(c.clients["op"], cmd)
    refute Enum.any?(hashes, &File.exists?(Path.join(dir, &1)))
    assert {:ok, _} = Lifecycle.archive_read(c.clients["app"], %{workflow_id: id})
  end

  defp restart(c) do
    stop_supervised!(:engine)
    start_supervised!({Loom, c.options}, id: :engine)
  end

  defp started(c, name) do
    assert {:ok, %{"workflow_id" => id}} = Loom.Client.submit(c.clients["app"], submission(name))

    attempt =
      Enum.reduce_while(1..500, nil, fn _, _ ->
        case Worker.pending(c.clients["worker"], %{"workflow_id" => id}) do
          {:ok, %{"attempts" => [a]}} ->
            {:halt, a["attempt_id"]}

          _ ->
            Process.sleep(10)
            {:cont, nil}
        end
      end)

    assert is_binary(attempt)
    identity = %{"workflow_id" => id, "attempt_id" => attempt, "claim_id" => name}
    assert {:ok, _} = Worker.claim(c.clients["worker"], identity)
    assert {:ok, _} = Worker.start(c.clients["worker"], identity)
    {id, identity}
  end

  defp complete(c, id, identity) do
    assert {:ok, _} =
             Worker.complete(
               c.clients["worker"],
               Map.merge(identity, %{
                 "outcome" => "completed",
                 "output" => %{"done" => true},
                 "receipt_ref" => "completion",
                 "usage_microunits" => 3
               })
             )

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), id, :completed)
  end

  defp archive(c, id) do
    {:ok, run} = Loom.Client.get(c.clients["app"], id)

    command = %{
      "command_id" => "archive-#{id}",
      "workflow_id" => id,
      "expected_revision" => run["revision"]
    }

    {:ok, manifest} = Lifecycle.archive_prepare(c.clients["op"], command)

    assert {:ok, _} =
             Lifecycle.archive_prune(
               c.clients["op"],
               Map.put(
                 %{command | "command_id" => "prune-#{id}"},
                 "manifest_digest",
                 manifest["manifest_digest"]
               )
             )
  end

  defp submission(name),
    do: %{
      "command_id" => name,
      "workflow" => "s6",
      "version" => "1",
      "host_run_id" => name,
      "input" => %{}
    }

  defp context(role),
    do: %{
      schema_version: 1,
      scope: %{
        application: "s6",
        tenant: if(role == "other", do: "b", else: "a"),
        resource: "runs"
      },
      actor: %{id: role, authority_ref: role}
    }

  defp credential(role, token) do
    c = context(role)

    %{
      "token_sha256" => Base.encode16(:crypto.hash(:sha256, token), case: :lower),
      "scope" => Map.new(c.scope, fn {k, v} -> {to_string(k), v} end),
      "actor" => Map.new(c.actor, fn {k, v} -> {to_string(k), v} end),
      "roles" => [
        Map.fetch!(
          %{
            "app" => "application",
            "other" => "application",
            "worker" => "worker",
            "op" => "operator",
            "account" => "accounting"
          },
          role
        )
      ],
      "workflows" => [["s6", "1"]]
    }
  end

  defp write_credentials(file, rows) do
    File.write!(file <> ".new", Jason.encode!(%{"version" => 1, "credentials" => rows}))
    File.rename!(file <> ".new", file)
  end
end
