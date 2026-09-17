defmodule Loom.Dashboard do
  @moduledoc """
  LiveView dashboard for a host-owned Loom instance. Actions are opt-in.

  Implement `resolve/1` in your host integration module. Resolve the current actor,
  scope and instance from the signed host session. This is called again on reads;
  never trust URL parameters as actor/tenant/instance configuration.
  """
  @callback resolve(session :: map()) ::
              {:ok, %{instance: GenServer.server(), context: map(), title: String.t()}}
              | {:error, term()}

  @doc "Optional UI capability hints. Native authorization remains authoritative."
  @callback actions(access :: map(), snapshot :: map()) :: [:approve | :reject | :cancel]

  @doc """
  Recheck current permission and authorize a server-built command. Gate commands
  omit `receipt_ref`: return `{:ok, receipt_ref}` backed by a host decision record
  bound to the full command and actor. Cancellation returns `:ok`. All other
  returns deny. Do not dispatch the command here; the dashboard uses the SDK.
  This callback must return promptly and be idempotent for the command ID.
  """
  @callback authorize_action(
              action :: :approve | :reject | :cancel,
              access :: map(),
              command :: map()
            ) ::
              :ok | {:ok, String.t()} | {:error, term()}
  @optional_callbacks actions: 2, authorize_action: 3
end
