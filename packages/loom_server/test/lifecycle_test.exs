# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.LifecycleTest do
  use ExUnit.Case, async: false
  alias Loom.Client.{Lifecycle, Worker}

  defmodule Policy do
    def authorize(action, _, _, %{table: t}),
      do: if(:ets.member(t, action), do: :deny, else: :allow)
  end

  defmodule Never do
    def execute(_, _), do: raise("remote only")
  end

  defmodule Archive do
    def get(hash, options), do: :loom_archive_files.get(hash, options)

    def put(hash, bytes, options) do
      :ok = :loom_archive_files.put(hash, bytes, options)
      if :ets.take(options.table, :lose_archive_reply) == [], do: :ok, else: {:error, :lost_reply}
    end
  end

  setup do
    root = Path.join(System.tmp_dir!(), "loom-s5-archive-#{System.unique_integer([:positive])}")
    table = :ets.new(:lifecycle_policy, [:public])
    fixture = Loom.Testing.fixture()

    fixture = %{
      fixture
      | name: "lifecycle",
        steps: [hd(fixture.steps)],
        limits: %{fixture.limits | max_cost_microunits: 100}
    }

    options = [
      id: "s5-#{System.unique_integer([:positive])}",
      name: __MODULE__.Instance,
      storage: Loom.ServerTestStorage.storage(),
      archive: %{module: Archive, options: %{directory: root, table: table}},
      authorization: %{module: Policy, options: %{table: table}},
      budget_microunits: 10000,
      operations: %{
        {"fixture.draft", "1"} => %{
          module: Never,
          options: %{},
          effect: :idempotent_mutation,
          dispatch: :remote,
          reserve_microunits: 10
        }
      }
    ]

    start_supervised!({Loom, options})

    server =
      start_supervised!(
        {Loom.Server,
         [
           instance: __MODULE__.Instance,
           workflows: %{{"lifecycle", "1"} => fixture},
           http: [port: 0],
           authenticate: fn token ->
             [role, tenant | rest] = String.split(token, ":")
             resource = List.first(rest) || "runs"

             {:ok,
              %{
                context: context(role, tenant, resource),
                workflows: [{"lifecycle", "1"}],
                roles: [
                  Map.fetch!(
                    %{
                      "app" => :application,
                      "op" => :operator,
                      "account" => :accounting,
                      "worker" => :worker
                    },
                    role
                  )
                ]
              }}
           end
         ]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    client = %{url: "http://127.0.0.1:#{port}", token: "op:a"}

    policy = %{
      "command_id" => "policy",
      "expected_revision" => 0,
      "min_age_ms" => 0,
      "max_workflows" => 100,
      "max_hot_workflows" => 10,
      "max_history_rows" => 100,
      "max_lifecycle_rows" => 1000
    }

    assert {:ok, _} = Lifecycle.policy_set(client, policy)
    on_exit(fn -> File.rm_rf!(root) end)
    %{client: client, table: table, root: root, options: options, policy: policy}
  end

  test "verified archive prunes payloads, preserves accounting and refuses redelivery", c do
    {id, identity, submit} = finished(c, "archive")
    assert {:ok, before} = Loom.Client.get(as(c, "app"), id)
    assert {:ok, budget_before} = Loom.Client.budget(as(c, "account"))

    command = %{
      "command_id" => "prepare",
      "workflow_id" => id,
      "expected_revision" => before["revision"]
    }

    assert {:ok, prepared} = Lifecycle.archive_prepare(c.client, command)
    assert {:ok, ^prepared} = Lifecycle.archive_prepare(c.client, command)
    assert {:ok, %{"total" => events}} = Loom.Client.event_feed(as(c, "app"), search: id)
    assert events > 0

    prune =
      Map.put(
        %{command | "command_id" => "prune"},
        "manifest_digest",
        prepared["manifest_digest"]
      )

    assert {:ok, %{"state" => "pruned"}} = Lifecycle.archive_prune(c.client, prune)
    assert {:ok, %{"state" => "pruned"}} = Lifecycle.archive_prune(c.client, prune)
    # An archived run leaves the event feed.
    assert {:ok, %{"total" => 0, "entries" => []}} =
             Loom.Client.event_feed(as(c, "app"), search: id)

    assert {:ok, %{"workflow_id" => ^id}} = Loom.Client.submit(as(c, "app"), submit)
    assert {:error, %{status: 409}} = Loom.Client.get(as(c, "app"), id)
    assert {:error, %{status: 409}} = Worker.claim(as(c, "worker"), identity)
    archived_snapshot = Map.delete(before, "parent_run")

    assert {:ok, %{"snapshot" => ^archived_snapshot}} =
             Lifecycle.archive_read(as(c, "app"), %{"workflow_id" => id})

    assert {:error, %{status: 404}} =
             Lifecycle.archive_read(as(c, "app", "b"), %{"workflow_id" => id})

    assert {:ok, budget_after} = Loom.Client.budget(as(c, "account"))
    assert budget_before == budget_after

    assert {:ok, %{"storage" => %{"hot_workflows" => 0, "archived_workflows" => 1}}} =
             Lifecycle.status(c.client, %{})

    :ets.insert(c.table, {:lifecycle_archive, true})
    assert {:error, %{status: 403}} = Lifecycle.archive_read(as(c, "app"), %{"workflow_id" => id})
  end

  test "missing or corrupted archive cannot authorize pruning", c do
    {id, _, _} = finished(c, "corrupt")
    {:ok, snap} = Loom.Client.get(as(c, "app"), id)

    cmd = %{
      "command_id" => "prepare",
      "workflow_id" => id,
      "expected_revision" => snap["revision"]
    }

    {:ok, prepared} = Lifecycle.archive_prepare(c.client, cmd)
    manifest = Path.join(c.root, prepared["manifest_digest"])
    bytes = File.read!(manifest)
    File.write!(manifest, "corrupt")

    prune =
      Map.put(%{cmd | "command_id" => "prune"}, "manifest_digest", prepared["manifest_digest"])

    assert {:error, _} = Lifecycle.archive_prune(c.client, prune)
    assert {:ok, ^snap} = Loom.Client.get(as(c, "app"), id)
    File.write!(manifest, bytes)
    assert {:ok, %{"state" => "pruned"}} = Lifecycle.archive_prune(c.client, prune)
  end

  test "archive publication survives a lost reply before the manifest is saved", c do
    {id, _, _} = finished(c, "lost-archive-reply")
    {:ok, snap} = Loom.Client.get(as(c, "app"), id)

    cmd = %{
      "command_id" => "prepare",
      "workflow_id" => id,
      "expected_revision" => snap["revision"]
    }

    :ets.insert(c.table, {:lose_archive_reply, true})
    assert {:error, _} = Lifecycle.archive_prepare(c.client, cmd)
    assert File.ls!(c.root) != []
    assert {:ok, prepared} = Lifecycle.archive_prepare(c.client, cmd)
    assert {:ok, ^prepared} = Lifecycle.archive_prepare(c.client, cmd)

    assert {:ok, %{"state" => "pruned"}} =
             Lifecycle.archive_prune(
               c.client,
               Map.put(
                 %{cmd | "command_id" => "prune"},
                 "manifest_digest",
                 prepared["manifest_digest"]
               )
             )
  end

  test "retained sessions and unsettled calls prevent archive", c do
    {id, identity, _} = started(c, "held")
    binding = Map.put(identity, "session_id", "s5-session")
    assert {:ok, _} = Worker.runtime_prepare(as(c, "worker"), binding)
    assert {:ok, _} = Worker.runtime_bound(as(c, "worker"), binding)
    complete(c, identity)
    {:ok, snap} = Loom.Client.get(as(c, "app"), id)

    cmd = %{
      "command_id" => "prepare",
      "workflow_id" => id,
      "expected_revision" => snap["revision"]
    }

    assert {:error, %{status: 409}} = Lifecycle.archive_prepare(c.client, cmd)

    assert {:ok, _} =
             Worker.runtime_stopped(
               as(c, "worker"),
               Map.put(binding, "receipt_ref", "verified-stop")
             )

    assert {:ok, _} = Lifecycle.archive_prepare(c.client, cmd)
  end

  test "tenant quotas drain hot storage but retain an identity ceiling", c do
    policy = %{
      c.policy
      | "command_id" => "small",
        "expected_revision" => 1,
        "max_workflows" => 2,
        "max_hot_workflows" => 1
    }

    assert {:ok, _} = Lifecycle.policy_set(c.client, policy)
    {id, _, _} = finished(c, "one")
    assert {:error, %{status: 429}} = Loom.Client.submit(as(c, "app"), submission("two"))

    assert {:error, %{status: 429}} =
             Loom.Client.submit(%{c.client | token: "app:a:other"}, submission("resource-bypass"))

    {:ok, snap} = Loom.Client.get(as(c, "app"), id)

    cmd = %{
      "command_id" => "prepare",
      "workflow_id" => id,
      "expected_revision" => snap["revision"]
    }

    {:ok, prepared} = Lifecycle.archive_prepare(c.client, cmd)

    assert {:ok, _} =
             Lifecycle.archive_prune(
               c.client,
               Map.put(
                 %{cmd | "command_id" => "prune"},
                 "manifest_digest",
                 prepared["manifest_digest"]
               )
             )

    finished(c, "two")
    assert {:error, %{status: 429}} = Loom.Client.submit(as(c, "app"), submission("three"))
    assert {:ok, _} = Loom.Client.submit(as(c, "app", "b"), submission("three"))
  end

  test "resumable import deduplicates batches, retains provenance and appends corrections", c do
    account = as(c, "account")

    rows = [
      %{
        "call_id" => "external-1",
        "microunits" => 5,
        "tokens" => 7,
        "receipt_ref" => "provider-1"
      },
      %{
        "call_id" => "external-2",
        "microunits" => nil,
        "tokens" => nil,
        "receipt_ref" => "provider-unknown"
      }
    ]

    open = %{
      "command_id" => "open",
      "batch_id" => "history",
      "source" => "provider",
      "unit_version" => "units-v1",
      "expected_rows" => 2
    }

    assert {:error, %{status: 403}} = Lifecycle.import_open(c.client, open)
    assert {:ok, _} = Lifecycle.import_open(account, open)

    for {row, n} <- Enum.with_index(rows) do
      chunk = %{
        "command_id" => "chunk-#{n}",
        "batch_id" => "history",
        "chunk_id" => "#{n}",
        "rows" => [row]
      }

      assert {:ok, receipt} = Lifecycle.import_chunk(account, chunk)
      assert {:ok, ^receipt} = Lifecycle.import_chunk(account, chunk)
    end

    assert {:ok, %{"new_rows" => 2, "complete" => true} = preview} =
             Lifecycle.import_preview(account, %{"batch_id" => "history"})

    activate = %{
      "command_id" => "activate",
      "batch_id" => "history",
      "digest" => preview["digest"]
    }

    assert {:ok, result} = Lifecycle.import_activate(account, activate)
    assert {:ok, ^result} = Lifecycle.import_activate(account, activate)

    assert {:ok,
            %{
              "accounting" => %{"rows" => 2, "microunits" => 5, "unknown" => true},
              "storage" => %{"workflows" => 0}
            }} = Lifecycle.status(c.client, %{})

    assert {:ok, %{"workflow_id" => blocked}} =
             Loom.Client.submit(as(c, "app"), submission("unknown-budget"))

    assert {:ok, denied} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app", "a"), blocked, :failed)

    assert Enum.any?(
             Enum.flat_map(denied.steps, & &1.attempts),
             &(&1.budget.reason == :budget_history_unknown)
           )

    assert {:ok, _} =
             Lifecycle.import_open(account, %{
               open
               | "command_id" => "open-2",
                 "batch_id" => "duplicate"
             })

    assert {:ok, _} =
             Lifecycle.import_chunk(account, %{
               "command_id" => "dup-chunk",
               "batch_id" => "duplicate",
               "chunk_id" => "0",
               "rows" => rows
             })

    assert {:ok, %{"new_rows" => 0, "duplicate_rows" => 2} = p2} =
             Lifecycle.import_preview(account, %{"batch_id" => "duplicate"})

    assert {:ok, _} =
             Lifecycle.import_activate(account, %{
               activate
               | "command_id" => "activate-2",
                 "batch_id" => "duplicate",
                 "digest" => p2["digest"]
             })

    correction = %{
      "command_id" => "correction",
      "call_id" => "external-2",
      "expected_revision" => 0,
      "microunits" => 3,
      "tokens" => 4,
      "receipt_ref" => "late-provider"
    }

    assert {:ok, %{"original" => %{"microunits" => nil}, "corrections" => [_]}} =
             Lifecycle.history_correct(account, correction)

    assert {:ok, %{"accounting" => %{"rows" => 2, "microunits" => 8, "unknown" => false}}} =
             Lifecycle.status(c.client, %{})

    assert {:ok, %{"entries" => []}} =
             Lifecycle.history_list(as(c, "account", "b"), %{"after_id" => "", "limit" => 32})
  end

  test "native call identity cannot also be activated as historical usage", c do
    {_, identity, _} = started(c, "native-call")

    call =
      Map.merge(identity, %{"call_id" => "same-call", "max_tokens" => 10, "max_microunits" => 10})

    assert {:ok, _} = Worker.reserve_usage(as(c, "worker"), call)
    account = as(c, "account")

    assert {:ok, _} =
             Lifecycle.import_open(account, %{
               "command_id" => "open",
               "batch_id" => "b",
               "source" => "provider",
               "unit_version" => "1",
               "expected_rows" => 1
             })

    assert {:ok, _} =
             Lifecycle.import_chunk(account, %{
               "command_id" => "chunk",
               "batch_id" => "b",
               "chunk_id" => "1",
               "rows" => [
                 %{
                   "call_id" => "same-call",
                   "microunits" => 3,
                   "tokens" => 4,
                   "receipt_ref" => "r"
                 }
               ]
             })

    assert {:ok, %{"conflicts" => ["same-call"]} = preview} =
             Lifecycle.import_preview(account, %{"batch_id" => "b"})

    assert {:error, %{status: 409}} =
             Lifecycle.import_activate(account, %{
               "command_id" => "activate",
               "batch_id" => "b",
               "digest" => preview["digest"]
             })
  end

  test "bounded retention sweep is replayable and reports per-workflow outcomes", c do
    finished(c, "sweep-one")
    finished(c, "sweep-two")
    assert {:ok, %{outcomes: results, next_after: cursor}} = Loom.Client.Retention.sweep(c.client)
    assert length(results) == 2
    assert Enum.all?(results, &match?(%{result: {:ok, %{"state" => "pruned"}}}, &1))
    assert {:ok, %{outcomes: [], next_after: nil}} = Loom.Client.Retention.sweep(c.client, cursor)
    assert {:ok, %{outcomes: []}} = Loom.Client.Retention.sweep(c.client)

    assert {:ok,
            %{"usage" => %{"total_microunits" => 6}, "storage" => %{"archived_workflows" => 2}}} =
             Lifecycle.status(c.client, %{})
  end

  test "concurrent activation charges once and blocks native reuse of historical call identity",
       c do
    {_, identity, _} = started(c, "historical-call")
    account = as(c, "account")

    row = %{
      "call_id" => "historical-only",
      "microunits" => 7,
      "tokens" => 4,
      "receipt_ref" => "provider-call"
    }

    commands =
      for batch <- ["first", "second"] do
        assert {:ok, _} =
                 Lifecycle.import_open(account, %{
                   "command_id" => "open-#{batch}",
                   "batch_id" => batch,
                   "source" => "provider",
                   "unit_version" => "1",
                   "expected_rows" => 1
                 })

        assert {:ok, _} =
                 Lifecycle.import_chunk(account, %{
                   "command_id" => "chunk-#{batch}",
                   "batch_id" => batch,
                   "chunk_id" => "1",
                   "rows" => [row]
                 })

        assert {:ok, preview} = Lifecycle.import_preview(account, %{"batch_id" => batch})
        %{"command_id" => "activate-#{batch}", "batch_id" => batch, "digest" => preview["digest"]}
      end

    results =
      Task.async_stream(commands, &Lifecycle.import_activate(account, &1), ordered: false)
      |> Enum.to_list()

    assert Enum.all?(results, &match?({:ok, {:ok, _}}, &1))

    assert {:ok, %{"accounting" => %{"rows" => 1, "microunits" => 7}}} =
             Lifecycle.status(c.client, %{})

    assert {:error, %{status: 422, response: %{"error" => %{"code" => "call_conflict"}}}} =
             Worker.reserve_usage(
               as(c, "worker"),
               Map.merge(identity, %{
                 "call_id" => "historical-only",
                 "max_tokens" => 10,
                 "max_microunits" => 10
               })
             )
  end

  defp finished(c, name) do
    result = {_, identity, _} = started(c, name)
    complete(c, identity)
    result
  end

  defp started(c, name) do
    cmd = submission(name)
    assert {:ok, %{"workflow_id" => id}} = Loom.Client.submit(as(c, "app"), cmd)

    attempt =
      eventually(fn ->
        case Worker.pending(as(c, "worker"), %{"workflow_id" => id}) do
          {:ok, %{"attempts" => [a]}} -> a
          _ -> false
        end
      end)

    identity = %{
      "workflow_id" => id,
      "attempt_id" => attempt["attempt_id"],
      "claim_id" => "claim-#{name}"
    }

    assert {:ok, _} = Worker.claim(as(c, "worker"), identity)
    assert {:ok, _} = Worker.start(as(c, "worker"), identity)
    {id, identity, cmd}
  end

  defp complete(c, identity) do
    assert {:ok, _} =
             Worker.complete(
               as(c, "worker"),
               Map.merge(identity, %{
                 "outcome" => "completed",
                 "output" => %{"proof" => "result"},
                 "receipt_ref" => "done",
                 "usage_microunits" => 3
               })
             )

    assert {:ok, _} =
             Loom.Testing.await_status(
               __MODULE__.Instance,
               context("app", "a"),
               identity["workflow_id"],
               :completed
             )
  end

  defp submission(name),
    do: %{
      "command_id" => name,
      "workflow" => "lifecycle",
      "version" => "1",
      "host_run_id" => name,
      "input" => %{"payload" => String.duplicate("x", 2048)}
    }

  defp as(c, role, tenant \\ "a"), do: %{c.client | token: "#{role}:#{tenant}"}

  defp context(role, tenant, resource \\ "runs"),
    do: %{
      schema_version: 1,
      scope: %{application: "s5", tenant: tenant, resource: resource},
      actor: %{id: "#{role}:#{tenant}", authority_ref: role}
    }

  defp eventually(f, n \\ 500)
  defp eventually(_, 0), do: flunk("lifecycle timeout")

  defp eventually(f, n) do
    case f.() do
      false ->
        Process.sleep(10)
        eventually(f, n - 1)

      value ->
        value
    end
  end
end
