# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Instance do
  @moduledoc """
  Starts the native Loom supervisor in a host's supervision tree.

  `:id` is a persistent binary namespace; `:name` is an optional OTP process name.
  Use distinct IDs for independent instances and one active owner per namespace.
  Storage must be explicit. `storage: :ets` is ephemeral. `storage: {:postgres, pool}` accepts a
  pool started by `Loom.Postgres.start_pool/2`. PostgreSQL ownership loss stops
  the entire instance; its temporary child specification requires explicit host
  restart after that shutdown. Startup does not grant execution authority.
  """

  def child_spec(options) do
    options = Map.new(options)

    %{
      id: {__MODULE__, Map.fetch!(options, :id)},
      start: {__MODULE__, :start_link, [options]},
      type: :supervisor,
      restart: :loom_instance.child_spec(Map.delete(options, :name)).restart,
      shutdown: :infinity
    }
  end

  def start_link(options) do
    {name, native} = Map.pop(Map.new(options), :name)

    case name do
      nil -> :loom_instance.start_link(native)
      name when is_atom(name) -> :loom_instance.start_link({:local, name}, native)
      {:global, _} = name -> :loom_instance.start_link(name, native)
      {:via, _, _} = name -> :loom_instance.start_link(name, native)
      _ -> {:error, :invalid_instance_name}
    end
  end

  @doc "Whether `limits` is a valid `rate_limits` option."
  def valid_rate_limits?(limits), do: :loom_rate_limit.valid(limits)

  @doc "Whether `breakers` is a valid `circuit_breakers` option."
  def valid_circuit_breakers?(breakers), do: :loom_circuit_breaker.valid(breakers)

  @doc "Wait until native recovery finishes before exposing the instance to clients."
  def await_recovery(instance) do
    GenServer.call(:loom_instance.service(instance, :loom_instance_recovery), :ready, 30_000)
  end
end
