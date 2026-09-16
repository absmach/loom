defmodule Loom.Dashboard do
  @moduledoc """
  Read-only LiveView dashboard for a host-owned Loom instance.

  Implement `resolve/1` in your host integration module. Resolve the current actor,
  scope and instance from the signed host session. This is called again on reads;
  never trust URL parameters as actor/tenant/instance configuration.
  """
  @callback resolve(session :: map()) ::
              {:ok, %{instance: GenServer.server(), context: map(), title: String.t()}}
              | {:error, term()}
end
