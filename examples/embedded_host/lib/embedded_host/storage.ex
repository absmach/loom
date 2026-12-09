# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule EmbeddedHost.Storage do
  @moduledoc "Owns the host runtime pool; schemas must be migrated before startup."
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  def backend, do: GenServer.call(__MODULE__, :backend)

  def child_spec(options) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [options]},
      restart: if(postgres?(), do: :temporary, else: :permanent),
      significant: postgres?()
    }
  end

  def postgres?, do: Application.fetch_env!(:embedded_host, :storage) == :postgres

  def instance(options) do
    # Resolve the pool only at child startup, but retain the SDK's SQL fail-stop
    # contract: neither pool nor instance loss may automatically reacquire ownership.
    Supervisor.child_spec({Loom, options},
      start: {__MODULE__, :start_instance, [options]},
      restart: if(postgres?(), do: :temporary, else: :permanent),
      significant: postgres?()
    )
  end

  def start_instance(options), do: Loom.start_link(Keyword.put(options, :storage, backend()))

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)

    case Application.fetch_env!(:embedded_host, :storage) do
      :postgres ->
        # Keep closures out of runtime.exs: release providers write textual config.
        config = Application.fetch_env!(:embedded_host, :postgres)
        config = Map.put_new(config, :password, fn -> System.fetch_env!("LOOM_PG_PASSWORD") end)

        with {:ok, pool} <-
               Loom.Postgres.start_pool(
                 :embedded_host_postgres,
                 config
               ) do
          monitor = Process.monitor(Process.whereis(:embedded_host_postgres))
          {:ok, %{backend: {:postgres, pool}, monitor: monitor}}
        else
          error -> {:stop, error}
        end

      :ets ->
        {:ok, %{backend: :ets}}

      _ ->
        {:stop, :invalid_storage_mode}
    end
  end

  @impl true
  def handle_call(:backend, _, state), do: {:reply, state.backend, state}

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{monitor: ref} = state),
    do: {:stop, :postgres_pool_lost, state}

  @impl true
  def terminate(_, %{backend: {:postgres, pool}}) do
    try do
      Loom.Postgres.stop_pool(pool)
    catch
      # During VM shutdown the pooler application may already be stopping.
      :exit, _ -> :ok
    end
  end

  def terminate(_, _), do: :ok
end
