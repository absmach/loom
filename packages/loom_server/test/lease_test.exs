# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.LeaseTest do
  use ExUnit.Case, async: false
  alias Loom.Client.Leases

  # A serialized product transaction fixture. PostgreSQL receiver qualification
  # must independently prove the same compare-and-write boundary.
  defmodule Receiver do
    use GenServer
    def start_link(_), do: GenServer.start_link(__MODULE__, %{})
    def init(_), do: {:ok, %{fence: 0, receipts: %{}}}

    def handle_call({:install, grant, ref}, _, s) do
      if grant["fence"] > s.fence do
        proof = %{
          fence: grant["fence"],
          holder_id: grant["holder_id"],
          expires_at_unix_ms: grant["expires_at_unix_ms"]
        }

        {:reply, :ok,
         Map.merge(s, proof)
         |> Map.put(:active, false)
         |> Map.put(:revoked, false)
         |> Map.put(:receipts, Map.put(s.receipts, ref, proof))}
      else
        {:reply, :stale, s}
      end
    end

    def handle_call({:receipt, ref}, _, s), do: {:reply, s.receipts[ref], s}

    def handle_call({:activate, grant}, _, s) do
      allowed =
        grant["active"] and s[:revoked] != true and grant["fence"] == s.fence and
          grant["holder_id"] == s[:holder_id] and
          grant["expires_at_unix_ms"] == s[:expires_at_unix_ms]

      {:reply, if(allowed, do: :ok, else: :stale),
       if(allowed, do: Map.put(s, :active, true), else: s)}
    end

    def handle_call({:revoke, fence, ref}, _, s) do
      if fence == s.fence do
        proof = Map.take(s, [:fence, :holder_id, :expires_at_unix_ms]) |> Map.put(:revoked, true)

        {:reply, :ok,
         %{s | active: false, revoked: true, receipts: Map.put(s.receipts, ref, proof)}}
      else
        {:reply, :stale, s}
      end
    end

    def handle_call({:write, fence, holder}, _, s) do
      allowed =
        s[:active] == true and fence == s.fence and holder == s[:holder_id] and
          System.system_time(:millisecond) < s[:expires_at_unix_ms]

      {:reply, if(allowed, do: :written, else: :stale), s}
    end
  end

  # Product-owned SQL tables in the disposable qualification database. These
  # mutations and fence predicates share a single transaction/row lock.
  defmodule PGReceiver do
    use GenServer
    def start_link(pool), do: GenServer.start_link(__MODULE__, pool)

    def init(pool) do
      key = "receiver-#{System.unique_integer([:positive])}"

      {:ok, {:ok, 1}} =
        :loom_pg_host_tx.run(pool, fn tx ->
          query(
            tx,
            "INSERT INTO public.lease_receiver(id,fence,active,writes) VALUES($1,0,false,0)",
            [key]
          )
        end)

      {:ok, %{pool: pool, key: key}}
    end

    def handle_call(command, _, s) do
      {:ok, reply} = :loom_pg_host_tx.run(s.pool, fn tx -> apply_command(tx, s.key, command) end)
      {:reply, reply, s}
    end

    defp apply_command(tx, key, {:install, grant, ref}) do
      params = [key, grant["fence"], grant["holder_id"], grant["expires_at_unix_ms"]]

      case query(
             tx,
             "UPDATE public.lease_receiver SET fence=$2,holder=$3,expires=$4,active=false,revoked=false WHERE id=$1 AND fence<$2",
             params
           ) do
        {:ok, 1} ->
          {:ok, 1} =
            query(
              tx,
              "INSERT INTO public.lease_receiver_receipts(id,receipt,fence,holder,expires) VALUES($1,$2,$3,$4,$5)",
              [key, ref | tl(params)]
            )

          :ok

        {:ok, 0} ->
          :stale
      end
    end

    defp apply_command(tx, key, {:receipt, ref}) do
      case query(
             tx,
             "SELECT fence,holder,expires,revoked FROM public.lease_receiver_receipts WHERE id=$1 AND receipt=$2",
             [key, ref]
           ) do
        {:ok, _, [{fence, holder, expires, revoked}]} ->
          proof = %{fence: fence, holder_id: holder, expires_at_unix_ms: expires}
          if revoked, do: Map.put(proof, :revoked, true), else: proof

        {:ok, _, []} ->
          nil
      end
    end

    defp apply_command(tx, key, {:activate, grant}) do
      if grant["active"] do
        case query(
               tx,
               "UPDATE public.lease_receiver SET active=true WHERE id=$1 AND fence=$2 AND holder=$3 AND expires=$4 AND NOT revoked AND expires>extract(epoch from clock_timestamp())*1000",
               [key, grant["fence"], grant["holder_id"], grant["expires_at_unix_ms"]]
             ) do
          {:ok, 1} -> :ok
          {:ok, 0} -> :stale
        end
      else
        :stale
      end
    end

    defp apply_command(tx, key, {:revoke, fence, ref}) do
      case query(
             tx,
             "UPDATE public.lease_receiver SET active=false,revoked=true WHERE id=$1 AND fence=$2 RETURNING holder,expires",
             [key, fence]
           ) do
        {:ok, 1, _, [{holder, expires}]} ->
          {:ok, 1} =
            query(
              tx,
              "INSERT INTO public.lease_receiver_receipts(id,receipt,fence,holder,expires,revoked) VALUES($1,$2,$3,$4,$5,true)",
              [key, ref, fence, holder, expires]
            )

          :ok

        {:ok, 0, _, []} ->
          :stale
      end
    end

    defp apply_command(tx, key, {:write, fence, holder}) do
      case query(
             tx,
             "UPDATE public.lease_receiver SET writes=writes+1 WHERE id=$1 AND fence=$2 AND holder=$3 AND active AND expires>extract(epoch from clock_timestamp())*1000",
             [key, fence, holder]
           ) do
        {:ok, 1} -> :written
        {:ok, 0} -> :stale
      end
    end

    defp query(tx, sql, params), do: :loom_pg_host_tx.query(tx, sql, params)
  end

  defmodule Policy do
    def authorize(action, _, %{lease: lease, command: command}, %{receiver: receiver})
        when action in [:lease_activate, :lease_release] do
      expected = Map.take(lease, [:fence, :holder_id, :expires_at_unix_ms])

      expected =
        if action == :lease_release, do: Map.put(expected, :revoked, true), else: expected

      if GenServer.call(receiver, {:receipt, command.receipt_ref}) == expected,
        do: :allow,
        else: :deny
    end

    def authorize(_, _, _, _), do: :allow
  end

  defmodule Effect do
    def execute(e, %{receiver: receiver}) do
      if e.operation == "fixture.publish" do
        grant = e.input["workflow"]

        outcome =
          case GenServer.call(receiver, {:write, grant["fence"], grant["holder"]}) do
            :written -> :completed
            :stale -> :failed
          end

        Loom.Operation.result(e, outcome, %{})
        |> Map.merge(%{receipt_ref: "publish", usage_microunits: 0})
      else
        result =
          Loom.Operation.result(e, :completed, %{"candidate" => "verified"})
          |> Map.merge(%{receipt_ref: "candidate", usage_microunits: 7})

        if e.loop.phase == :verify do
          digest = Base.encode16(:crypto.hash(:sha256, "candidate"), case: :lower)

          Map.put(result, :progress, %{
            candidate_digest: digest,
            progress_digest: digest,
            decision: :satisfied
          })
        else
          result
        end
      end
    end
  end

  setup do
    receiver =
      case Loom.ServerTestStorage.storage() do
        {:postgres, pool} -> start_supervised!({PGReceiver, pool})
        :ets -> start_supervised!(Receiver)
      end

    instance =
      start_supervised!(
        {Loom,
         [
           id: "lease-#{System.unique_integer([:positive])}",
           storage: Loom.ServerTestStorage.storage(),
           budget_microunits: 1000,
           operations:
             Map.new(["fixture.generate", "fixture.verify", "fixture.publish"], fn op ->
               {{op, "1"},
                %{
                  module: Effect,
                  options: %{receiver: receiver},
                  effect: :idempotent_mutation,
                  reserve_microunits: if(op == "fixture.publish", do: 0, else: 10)
                }}
             end),
           authorization: %{module: Policy, options: %{receiver: receiver}}
         ]}
      )

    server =
      start_supervised!(
        {Loom.Server,
         [
           instance: instance,
           workflows: %{},
           http: [port: 0],
           authenticate: fn token ->
             {:ok,
              %{
                context: %{
                  schema_version: 1,
                  scope: %{application: "lease", tenant: token, resource: "apps"},
                  actor: %{id: "app", authority_ref: "fixture"}
                },
                workflows: []
              }}
           end
         ]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    %{
      instance: instance,
      receiver: receiver,
      client: %{url: "http://127.0.0.1:#{port}", token: "tenant"}
    }
  end

  test "handover activates only with product evidence and fences a still-running old holder", c do
    prepare = %{
      "resource_id" => "app",
      "command_id" => "first",
      "expected_fence" => 0,
      "holder_id" => "worker-1",
      "ttl_ms" => 30_000
    }

    assert {:ok, first} = Leases.prepare(c.client, prepare)
    assert first["state"] == "pending"
    refute first["active"]
    assert {:ok, ^first} = Leases.prepare(c.client, prepare)

    activation = %{
      "resource_id" => "app",
      "command_id" => "activate-first",
      "expected_fence" => 1,
      "receipt_ref" => "receipt-1"
    }

    assert {:error, %{status: 403}} = Leases.activate(c.client, activation)
    assert :ok = GenServer.call(c.receiver, {:install, first, "receipt-1"})
    assert :stale = GenServer.call(c.receiver, {:write, 1, "worker-1"})
    assert {:ok, active} = Leases.activate(c.client, activation)
    assert active["active"]
    assert {:ok, ^active} = Leases.activate(c.client, activation)
    assert :ok = GenServer.call(c.receiver, {:activate, active})
    assert :written = GenServer.call(c.receiver, {:write, 1, "worker-1"})

    assert {:ok, second} =
             Leases.prepare(c.client, %{
               prepare
               | "command_id" => "second",
                 "expected_fence" => 1,
                 "holder_id" => "worker-2"
             })

    assert second["fence"] == 2
    assert :ok = GenServer.call(c.receiver, {:install, second, "receipt-2"})
    assert :stale = GenServer.call(c.receiver, {:write, 1, "worker-1"})
    assert :stale = GenServer.call(c.receiver, {:install, first, "old-receipt"})

    assert {:ok, %{"active" => true} = active_second} =
             Leases.activate(
               c.client,
               %{
                 activation
                 | "command_id" => "activate-second",
                   "expected_fence" => 2,
                   "receipt_ref" => "receipt-2"
               }
             )

    assert :ok = GenServer.call(c.receiver, {:activate, active_second})
    assert :written = GenServer.call(c.receiver, {:write, 2, "worker-2"})

    release = %{
      "resource_id" => "app",
      "command_id" => "release",
      "expected_fence" => 2,
      "receipt_ref" => "release-receipt"
    }

    assert {:error, %{status: 403}} = Leases.release(c.client, release)
    assert :ok = GenServer.call(c.receiver, {:revoke, 2, "release-receipt"})
    assert {:ok, released} = Leases.release(c.client, release)
    assert {:ok, ^released} = Leases.release(c.client, release)
    assert :stale = GenServer.call(c.receiver, {:activate, active_second})
    assert :stale = GenServer.call(c.receiver, {:write, 2, "worker-2"})

    assert {:error, _} = Leases.prepare(c.client, %{prepare | "command_id" => "stale"})
    assert {:error, _} = Leases.prepare(c.client, %{prepare | "holder_id" => "changed"})

    assert {:ok, %{"fence" => 0}} =
             Leases.get(%{c.client | token: "another-tenant"}, %{"resource_id" => "app"})
  end

  test "a verified child cannot publish using a fence superseded while waiting", c do
    context = %{
      schema_version: 1,
      scope: %{application: "lease", tenant: "tenant", resource: "apps"},
      actor: %{id: "app", authority_ref: "fixture"}
    }

    grant = fn expected, holder ->
      {:ok, pending} =
        Leases.prepare(c.client, %{
          "resource_id" => "app",
          "command_id" => "prepare-#{holder}",
          "expected_fence" => expected,
          "holder_id" => holder,
          "ttl_ms" => 30_000
        })

      :ok = GenServer.call(c.receiver, {:install, pending, "receipt-#{holder}"})

      {:ok, active} =
        Leases.activate(c.client, %{
          "resource_id" => "app",
          "command_id" => "activate-#{holder}",
          "expected_fence" => expected + 1,
          "receipt_ref" => "receipt-#{holder}"
        })

      :ok = GenServer.call(c.receiver, {:activate, active})
      active
    end

    first = grant.(0, "old")
    base = Loom.Testing.fixture()
    base = %{base | steps: [], limits: %{base.limits | max_steps: 32, max_cost_microunits: 100}}

    child =
      Loom.Workflow.loop(
        base,
        "verify",
        %{operation: "fixture.generate", operation_version: "1", input: %{}},
        %{operation: "fixture.verify", operation_version: "1", input: %{}},
        max_iterations: 2
      )

    workflow =
      base
      |> Loom.Workflow.child("candidate", child, %{})
      |> Loom.Workflow.wait("review", "reviewed", 30_000, ["candidate"])
      |> Loom.Workflow.operation("publish", "fixture.publish", "1", dependencies: ["review"])

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        c.instance,
        context,
        Loom.Workflow.submission(workflow, "fenced-loop", "fenced-loop", %{
          "fence" => first["fence"],
          "holder" => "old"
        })
      )

    snapshot = await_wait(c.instance, context, id)
    _second = grant.(1, "new")
    assert :stale = GenServer.call(c.receiver, {:activate, first})

    {:ok, _} =
      Loom.signal(c.instance, context, %{
        schema_version: 1,
        workflow_id: id,
        command_id: "reviewed",
        expected_revision: snapshot.revision,
        step_id: "review",
        signal_name: "reviewed",
        value: true
      })

    assert {:ok, stopped} = Loom.Testing.await_status(c.instance, context, id, :failed)
    assert Enum.find(stopped.steps, &(&1.id == "publish")).status == :failed
    child_id = Enum.find(stopped.steps, &(&1.id == "candidate")).child_workflow_id
    {:ok, child_run} = Loom.get(c.instance, context, child_id)
    assert child_run.status == :completed

    assert Enum.sum(for s <- child_run.steps, a <- s.attempts, do: a.budget.usage_microunits) ==
             14

    assert :written = GenServer.call(c.receiver, {:write, 2, "new"})
  end

  defp await_wait(instance, context, id, tries \\ 200)
  defp await_wait(_, _, _, 0), do: flunk("child did not join")

  defp await_wait(instance, context, id, tries) do
    {:ok, snapshot} = Loom.get(instance, context, id)

    if Enum.any?(snapshot.steps, &(&1.status == :waiting_signal)) do
      snapshot
    else
      Process.sleep(10)
      await_wait(instance, context, id, tries - 1)
    end
  end
end
