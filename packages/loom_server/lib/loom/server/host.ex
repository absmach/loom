# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Host do
  @moduledoc """
  PostgreSQL service supervision: runtime pool, named instance, HTTP listener.

  Required options are `pool_name` (trusted atom), `postgres` (runtime config),
  `instance` (Loom options including a stable `name` and `id`), and `server`
  (Loom.Server options without instance). Migrate separately before startup.
  `folder` (`Loom.Server.LiveFolder` options without instance) deploys a folder of
  workflows before the listener opens, and again whenever it changes.
  `children` are further processes to run beside the instance, started before the
  listener opens.
  The host stops when storage or instance ownership is lost. Its temporary child
  spec requires deliberate host restart. The listener cannot survive that loss.
  """
  use Supervisor

  def start_link(options), do: Supervisor.start_link(__MODULE__, options)

  def child_spec(options),
    do: %{
      id: {__MODULE__, Keyword.fetch!(options, :pool_name)},
      start: {__MODULE__, :start_link, [options]},
      type: :supervisor,
      restart: :temporary,
      shutdown: :infinity
    }

  @impl true
  def init(options) do
    {pool_name, instance, server} = configuration!(options)

    children = [
      {Loom.Server.Host.Storage, {pool_name, Keyword.fetch!(options, :postgres)}},
      %{
        id: :instance,
        start: {__MODULE__, :start_instance, [instance, pool_name]},
        type: :supervisor,
        restart: :temporary,
        significant: true,
        shutdown: :infinity
      }
    ]

    folder =
      case Keyword.fetch(options, :folder) do
        {:ok, folder} ->
          [{Loom.Server.LiveFolder, Keyword.put(folder, :instance, server[:instance])}]

        :error ->
          []
      end

    children =
      children ++
        folder ++
        Keyword.get(options, :children, []) ++
        [Supervisor.child_spec({Loom.Server, server}, id: :http)]

    Supervisor.init(children, strategy: :one_for_one, auto_shutdown: :any_significant)
  end

  @doc false
  def configuration!(options) do
    pool_name = Keyword.fetch!(options, :pool_name)
    true = is_atom(pool_name) and pool_name != nil
    instance = Keyword.fetch!(options, :instance)
    name = Keyword.fetch!(instance, :name)
    true = is_atom(name) and name != nil
    false = Keyword.has_key?(instance, :storage)
    %{module: _, options: _} = Keyword.fetch!(instance, :authorization)
    server = Keyword.put(Keyword.fetch!(options, :server), :instance, name)
    # Check listener configuration before opening storage.
    Loom.Server.Router.init(Keyword.delete(server, :http))

    {pool_name, instance, server}
  end

  @doc false
  def start_instance(options, pool_name) do
    backend = Loom.Server.Host.Storage.backend(pool_name)

    case Loom.start_link(Keyword.put(options, :storage, backend)) do
      {:ok, instance} ->
        # Complete native recovery before publishing an HTTP listener.
        case Loom.Instance.await_recovery(instance) do
          :ok ->
            {:ok, instance}

          error ->
            Supervisor.stop(instance)
            error
        end

      error ->
        error
    end
  end
end

defmodule Loom.Server.Host.Storage do
  @moduledoc false
  use GenServer

  def child_spec(options),
    do: %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [options]},
      restart: :temporary,
      significant: true
    }

  # A trusted pool name is already unique in the VM. Use global registration for
  # the wrapper without synthesizing atoms from configuration.
  def start_link({name, _} = options),
    do: GenServer.start_link(__MODULE__, options, name: {:global, {__MODULE__, name}})

  def backend(name), do: GenServer.call({:global, {__MODULE__, name}}, :backend)
  @impl true
  def init({name, config}) do
    Process.flag(:trap_exit, true)

    case Loom.Postgres.start_pool(name, config) do
      {:ok, pool} -> {:ok, %{pool: pool, monitor: Process.monitor(Process.whereis(name))}}
      error -> {:stop, error}
    end
  end

  @impl true
  def handle_call(:backend, _, state), do: {:reply, {:postgres, state.pool}, state}
  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{monitor: ref} = state),
    do: {:stop, :postgres_pool_lost, state}

  @impl true
  def terminate(_, state) do
    try do
      Loom.Postgres.stop_pool(state.pool)
    catch
      :exit, _ -> :ok
    end
  end
end
