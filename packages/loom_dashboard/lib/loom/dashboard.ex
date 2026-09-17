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
  @callback actions(access :: map(), snapshot :: map()) :: [
              :approve
              | :reject
              | :cancel
              | :reconcile
              | :cancel_effect
              | :resume
              | :retry
              | :schedule_retry
              | :cancel_retry
            ]

  @doc """
  Recheck current permission and authorize a server-built command. Gate commands
  omit `receipt_ref`: return `{:ok, receipt_ref}` backed by a host decision record
  bound to the full command and actor. Cancellation and outcome inspection return `:ok`. All other
  returns deny. Do not dispatch the command here; the dashboard uses the SDK.
  This callback must return promptly and be idempotent for the command ID.
  """
  @callback authorize_action(
              action ::
                :approve
                | :reject
                | :cancel
                | :reconcile
                | :cancel_effect
                | :resume
                | :retry
                | :schedule_retry
                | :cancel_retry,
              access :: map(),
              command :: map()
            ) ::
              :ok | {:ok, String.t()} | {:error, term()}
  @doc """
  List host-owned artifacts for an authorized workflow/step/attempt identity.
  Return at most 20 maps with a UTF-8 `label` (1–160 bytes) and a root-relative
  `path` (1–2048 bytes). This synchronous callback must return promptly, enforce
  artifact-specific permissions and bind its catalog lookup to the supplied
  access and full target. Return `{:ok, []}` when no artifacts are available.

  Paths must lead to host endpoints that resolve the current session and recheck
  native attempt access plus artifact permissions on every request. A rendered
  link is not authorization. Do not return credentials, filesystem paths or
  external/signed object-store URLs; the host endpoint owns byte delivery,
  redaction, retention and any authorized storage redirect.
  """
  @callback artifact_links(
              access :: map(),
              target :: %{workflow_id: String.t(), step_id: String.t(), attempt_id: String.t()}
            ) :: {:ok, [%{label: String.t(), path: String.t()}]} | {:error, term()}

  @optional_callbacks actions: 2, authorize_action: 3, artifact_links: 2
end
