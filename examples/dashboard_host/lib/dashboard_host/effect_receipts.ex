# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.EffectReceipts do
  @moduledoc """
  Host-owned draft mutations and durable receipts. The draft write and its
  receipt share one transaction; cancellation fences that same write boundary.
  This does not fence network calls or claim cleanup of an external executor.
  """
  use GenServer
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    {:postgres, pool} = storage = DashboardHost.Storage.backend()

    case Loom.Effects.open({:postgres, pool, "dashboard-host-effects"}, 4096) do
      {:ok, handle} -> {:ok, %{effects: handle, storage: storage}}
      error -> {:stop, error}
    end
  end

  @impl true
  def handle_call(:handle, _, state), do: {:reply, state.effects, state}
  def handle_call(:storage, _, state), do: {:reply, state.storage, state}

  def start(envelope), do: unwrap(Loom.Effects.accept(handle(), envelope), envelope)

  def commit(envelope, output) do
    Loom.Effects.complete(handle(), envelope, fn tx ->
      DashboardHost.PostgresEffects.commit(tx, envelope, output)
    end)
    |> unwrap(envelope)
  end

  def cancel(envelope), do: unwrap(Loom.Effects.cancel(handle(), envelope), envelope)

  def lookup(envelope) do
    case Loom.Effects.inspect(handle(), Map.delete(envelope, :result)) do
      {:ok, result} -> result
      {:error, _} -> nil
    end
  end

  def remember_submission(envelope, result) do
    {:postgres, pool} = storage()
    DashboardHost.PostgresEffects.remember_submission(pool, envelope, result)
  end

  def submission(envelope) do
    {:postgres, pool} = storage()
    DashboardHost.PostgresEffects.submission(pool, envelope)
  end

  def document(envelope) do
    {:postgres, pool} = storage()
    DashboardHost.PostgresEffects.document(pool, envelope)
  end

  defp unwrap({:ok, result}, _), do: result

  defp unwrap({:error, _}, envelope),
    do:
      Loom.Operation.result(envelope, :uncertain, %{
        "reason" => "No verified host evidence is available."
      })

  defp storage, do: GenServer.call(__MODULE__, :storage)
  defp handle, do: GenServer.call(__MODULE__, :handle)
end
