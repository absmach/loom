# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Three independent service VMs on the runner's owned disposable database.
defmodule S4PoolFixture do
  def authorize(_, _, _, _), do: :allow
  def execute(_, _), do: raise("remote execution must never invoke local adapter")

  def context(t),
    do: %{
      schema_version: 1,
      scope: %{application: "cold-pool", tenant: t, resource: "runs"},
      actor: %{id: "worker-" <> t, authority_ref: "fixture"}
    }

  def wait(instance, context, id) do
    Enum.reduce_while(1..500, nil, fn _, _ ->
      case Loom.Workers.pending(instance, context, %{workflow_id: id}) do
        {:ok, %{attempts: [attempt]}} ->
          {:halt, attempt.attempt_id}

        _ ->
          Process.sleep(10)
          {:cont, nil}
      end
    end) || raise("attempt not dispatched")
  end
end

[phase, file] = System.argv()

config = %{
  host: "127.0.0.1",
  port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
  database: "loom_pg_server",
  username: "loom_runtime",
  password: System.fetch_env!("LOOM_PG_TEST_RUNTIME_PASSWORD"),
  tls: :local
}

{:ok, pool} = Loom.Postgres.start_pool(:s4_pool_cold, config)

entry = %{
  module: S4PoolFixture,
  options: %{},
  effect: :billable,
  dispatch: :remote,
  pool: "generation",
  reserve_microunits: 20
}

{:ok, instance} =
  Loom.start_link(
    id: "s4-cold-pool",
    storage: {:postgres, pool},
    remote: %{recovery: :reattach},
    budget_microunits: 1000,
    authorization: %{module: S4PoolFixture, options: %{}},
    operations: %{{"fixture.draft", "1"} => entry}
  )

a = S4PoolFixture.context("a")
b = S4PoolFixture.context("b")
load = fn -> file |> File.read!() |> Jason.decode!() end

identity = fn state, key ->
  Map.new(state[key], fn {k, v} -> {String.to_existing_atom(k), v} end)
end

case phase do
  "seed" ->
    config = %{
      pool: "generation",
      command_id: "create",
      expected_revision: 0,
      limit: 0,
      application_limit: 1,
      account_limit: 1,
      rate_limit: 1000,
      window_ms: 60_000,
      accounts: [
        %{application: "cold-pool", tenant: "a", weight: 1},
        %{application: "cold-pool", tenant: "b", weight: 3}
      ]
    }

    {:ok, _} = Loom.Pools.configure(instance, a, config)
    fixture = Loom.Testing.fixture()

    fixture = %{
      fixture
      | steps: [hd(fixture.steps)],
        limits: %{fixture.limits | max_cost_microunits: 100, max_duration_ms: 300_000}
    }

    state =
      Map.new([{a, "a"}, {b, "b"}], fn {context, key} ->
        command = %{
          schema_version: 1,
          definition: fixture,
          command_id: "submit-" <> key,
          host_run_id: "host-" <> key,
          input: %{}
        }

        {:ok, %{workflow_id: id}} = Loom.submit(instance, context, command)
        attempt = S4PoolFixture.wait(instance, context, id)
        cmd = %{workflow_id: id, attempt_id: attempt, claim_id: "claim-" <> key}
        {:error, %{code: :pool_waiting}} = Loom.Workers.claim(instance, context, cmd)
        {key, cmd}
      end)

    {:ok, _} =
      Loom.Pools.configure(instance, a, %{
        config
        | command_id: "serve",
          expected_revision: 1,
          limit: 1
      })

    {:ok, _} = Loom.Workers.claim(instance, b, state["b"])
    {:ok, _} = Loom.Workers.start(instance, b, state["b"])
    binding = Map.put(state["b"], :session_id, "cold-session")
    {:ok, _} = Loom.Workers.runtime_prepare(instance, b, binding)
    {:ok, _} = Loom.Workers.runtime_bound(instance, b, binding)

    {:ok, _} =
      Loom.Workers.reserve_usage(
        instance,
        b,
        Map.merge(state["b"], %{call_id: "cold-call", max_tokens: 10, max_microunits: 10})
      )

    File.write!(file, Jason.encode!(state))

  "recover" ->
    state = load.()
    ca = identity.(state, "a")
    cb = identity.(state, "b")
    {:ok, %{revision: 2, usage: %{held: 1}}} = Loom.Pools.get(instance, a, %{pool: "generation"})

    {:ok, %{runtime_session: %{session_id: "cold-session", state: :running}}} =
      Loom.Workers.runtime_status(instance, b, cb)

    {:error, %{code: :pool_waiting}} = Loom.Workers.claim(instance, a, ca)

    report =
      Map.merge(cb, %{
        call_id: "cold-call",
        tokens: 4,
        microunits: 4,
        receipt_ref: "provider-proof"
      })

    {:ok, receipt} = Loom.Workers.capture_usage(instance, b, report)
    {:ok, ^receipt} = Loom.Workers.capture_usage(instance, b, report)

    {:ok, _} =
      Loom.Workers.complete(
        instance,
        b,
        Map.merge(cb, %{outcome: :completed, output: %{}, receipt_ref: "operation-proof"})
      )

    {:ok, _} = Loom.Testing.await_status(instance, b, cb.workflow_id, :completed)

    {:ok, %{usage: %{held: 1, retained_sessions: 1}}} =
      Loom.Pools.get(instance, a, %{pool: "generation"})

  "release" ->
    state = load.()
    ca = identity.(state, "a")
    cb = identity.(state, "b")

    {:ok, %{usage: %{held: 1, retained_sessions: 1}}} =
      Loom.Pools.get(instance, a, %{pool: "generation"})

    {:ok, %{status: :settled, settlement: %{microunits: 4}}} =
      Loom.Workers.usage_status(instance, b, Map.put(cb, :call_id, "cold-call"))

    stop = Map.merge(cb, %{session_id: "cold-session", receipt_ref: "observed-stop"})
    {:ok, receipt} = Loom.Workers.runtime_stopped(instance, b, stop)
    {:ok, ^receipt} = Loom.Workers.runtime_stopped(instance, b, stop)
    {:ok, _} = Loom.Workers.claim(instance, a, ca)
    {:ok, _} = Loom.Workers.start(instance, a, ca)

    {:ok, _} =
      Loom.Workers.complete(
        instance,
        a,
        Map.merge(ca, %{outcome: :completed, output: %{}, receipt_ref: "second-proof"})
      )

    {:ok, _} = Loom.Testing.await_status(instance, a, ca.workflow_id, :completed)
    {:ok, %{usage: %{held: 0}}} = Loom.Pools.get(instance, a, %{pool: "generation"})
end

IO.puts("S4 cold pool #{phase}: passed")
# Exercise connection/owner loss, not a graceful instance shutdown.
System.halt(0)
