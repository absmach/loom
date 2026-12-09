# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Owned local qualification process; controls arrive only over its private stdin.
defmodule HACandidateFixture do
  def authorize(_, _, _, _), do: :allow
  def execute(_, _), do: raise("remote worker required")

  def start do
    d = Loom.Testing.fixture()

    d = %{
      d
      | name: "ha",
        steps: [hd(d.steps)],
        limits: %{d.limits | max_cost_microunits: 100, max_duration_ms: 900_000}
    }

    principals =
      Map.new(
        for app <- ["a", "b"], role <- [:application, :worker] do
          token = if role == :worker, do: app <> "-worker", else: app

          {token,
           %{
             context: %{
               schema_version: 1,
               scope: %{application: "ha-" <> app, tenant: "fixture", resource: "runs"},
               actor: %{id: token, authority_ref: "fixture"}
             },
             workflows: [{"ha", "1"}],
             roles:
               if(role == :worker, do: [:worker], else: [:application, :operator, :accounting])
           }}
        end
      )

    config = %{
      host: "127.0.0.1",
      port: String.to_integer(System.fetch_env!("LOOM_HA_PG_PORT")),
      database: System.fetch_env!("LOOM_PG_DATABASE"),
      username: "loom_runtime",
      password: System.fetch_env!("LOOM_PG_PASSWORD"),
      tls: :local,
      pool_size: 8,
      connect_timeout_ms: 1000,
      statement_timeout_ms: 5000,
      lock_timeout_ms: 2000
    }

    {:ok, candidate} =
      Loom.Server.HA.start_link(
        pool_name: :ha_fixture_pool,
        postgres: config,
        ha: [retry_ms: 500, startup_timeout_ms: 10_000],
        instance: [
          id: "ha-qualification",
          budget_microunits: 1_000_000,
          name: __MODULE__.Instance,
          authorization: %{module: __MODULE__, options: %{}},
          remote: %{recovery: :reattach, max_outstanding: 64},
          operations: %{
            {"fixture.draft", "1"} => %{
              module: __MODULE__,
              options: %{},
              dispatch: :remote,
              effect: :billable,
              reserve_microunits: 2
            }
          }
        ],
        server: [
          http: [port: String.to_integer(System.fetch_env!("LOOM_HA_HTTP_PORT"))],
          workflows: %{{"ha", "1"} => d},
          authenticate: &Map.fetch(principals, &1)
        ]
      )

    spawn_link(fn -> sample(candidate) end)
    controls(candidate, nil)
  end

  def sample(candidate) do
    state = Loom.Server.HA.status(candidate)

    state =
      Map.merge(state, %{
        memory: :erlang.memory(:total),
        processes: :erlang.system_info(:process_count),
        monotonic_ms: System.monotonic_time(:millisecond)
      })

    path = System.fetch_env!("LOOM_HA_STATUS")
    File.write!(path <> ".tmp", Jason.encode!(state))
    File.rename!(path <> ".tmp", path)
    Process.sleep(250)
    sample(candidate)
  end

  def controls(candidate, saved) do
    case IO.read(:stdio, :line) do
      :eof ->
        GenServer.stop(candidate)

      line ->
        command = Jason.decode!(line)

        {result, saved} =
          case command["action"] do
            "freeze" ->
              %{store: {:loom_store_pg, %{owner: owner} = details} = store} =
                :loom_instance.dependencies(__MODULE__.Instance)

              :ok = :sys.suspend(owner)
              {Map.take(details, [:epoch, :session]), {store, owner}}

            "stale_write" ->
              {{:loom_store_pg, details}, _} = saved
              # Recovery may already have torn down the old pool. Exercise the
              # retained epoch/session over a healthy independent connection with
              # an alive borrower, so rejection must come from the SQL fence.
              {:ok, probe} =
                Loom.Postgres.start_pool(
                  :ha_stale_probe,
                  Map.put(details.pool.config, :pool_size, 1)
                )

              store = {:loom_store_pg, %{details | pool: probe, owner: self()}}

              result =
                try do
                  :loom_store.put(
                    store,
                    :capacity_controls,
                    {:capacity_control, "stale-candidate", %{invalid: true}}
                  )

                  "accepted"
                rescue
                  e in ErlangError -> inspect(e.original)
                end

              Loom.Postgres.stop_pool(probe)
              {%{result: result, healthy_connection: true, alive_borrower: true}, saved}

            "resume" ->
              {_, owner} = saved
              if Process.alive?(owner), do: :sys.resume(owner)
              {%{resumed: true}, nil}

            "gc" ->
              for p <- Process.list(), do: :erlang.garbage_collect(p)
              {%{memory: :erlang.memory(:total)}, saved}
          end

        File.write!(command["reply"], Jason.encode!(result))
        controls(candidate, saved)
    end
  end
end

HACandidateFixture.start()
