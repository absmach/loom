# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.Storage do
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

  def postgres?, do: Application.fetch_env!(:dashboard_host, :storage) == :postgres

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

    case Application.fetch_env!(:dashboard_host, :storage) do
      :postgres ->
        # Keep closures out of runtime.exs: release providers write textual config.
        config = Application.fetch_env!(:dashboard_host, :postgres)
        config = Map.put_new(config, :password, &DashboardHost.Secrets.password!/0)

        with :ok <- credentials_ready(config),
             {:ok, pool} <-
               Loom.Postgres.start_pool(
                 :dashboard_host_postgres,
                 config
               ) do
          if DashboardHost.PostgresEffects.ready?(pool) and admin_ready?(pool) and
               restore_migration_authority(pool) == :ok do
            monitor = Process.monitor(Process.whereis(:dashboard_host_postgres))
            {:ok, %{backend: {:postgres, pool}, monitor: monitor}}
          else
            Loom.Postgres.stop_pool(pool)
            {:stop, :host_schema_not_ready}
          end
        else
          error -> {:stop, error}
        end

      _ ->
        {:stop, :invalid_storage_mode}
    end
  end

  defp admin_ready?(pool) do
    :loom_pg_pool.with_connection(pool, fn connection ->
      match?(
        {:ok, _, []},
        :loom_pg_connection.query(
          connection,
          "SELECT w.workspace_id FROM public.dashboard_host_workspaces w, public.dashboard_host_admin_commands c, public.dashboard_host_deliveries d WHERE false",
          []
        )
      )
    end)
  end

  defp credentials_ready(config) do
    # Explicit programmatic credentials remain supported; normal runtime uses the
    # private file/environment provider and validates it before opening a pool.
    if config.password == (&DashboardHost.Secrets.password!/0) do
      case DashboardHost.Secrets.password() do
        {:ok, _} -> :ok
        error -> error
      end
    else
      :ok
    end
  end

  defp install_authority({:ok, key}) do
    Application.put_env(:dashboard_host, :receipt_key, key)
    :ok
  end

  defp install_authority(error), do: error

  # Imported receipts retain their original authority. A configured file must agree
  # with that authority; fresh PostgreSQL stores always require the private file.
  defp restore_migration_authority(pool) do
    :loom_pg_pool.with_connection(pool, fn connection ->
      with {:ok, _, [{imported}]} <-
             :loom_pg_connection.query(
               connection,
               "SELECT EXISTS(SELECT 1 FROM loom.import_receipts WHERE instance_id=$1 AND state='activated')",
               ["dashboard-demo"]
             ) do
        if imported do
          with {:ok, _, [{payload}]} <-
                 :loom_pg_connection.query(
                   connection,
                   "SELECT payload FROM public.dashboard_host_migration_settings WHERE setting_key='receipt_key'",
                   []
                 ),
               {:ok, key} when is_binary(key) and byte_size(key) == 32 <-
                 :loom_pg_codec.decode(payload) do
            if Application.get_env(:dashboard_host, :receipt_key_file) do
              case DashboardHost.Secrets.receipt_key() do
                {:ok, ^key} -> install_authority({:ok, key})
                _ -> {:error, :migration_authority_unavailable}
              end
            else
              install_authority({:ok, key})
            end
          else
            _ -> {:error, :migration_authority_unavailable}
          end
        else
          install_authority(DashboardHost.Secrets.receipt_key())
        end
      else
        _ -> {:error, :migration_authority_unavailable}
      end
    end)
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
