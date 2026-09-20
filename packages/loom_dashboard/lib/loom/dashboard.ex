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
  Opt into bulk controls with `[:cancel]`, `[:retry]` or both. Requires the matching
  per-run `actions/2` hint and `authorize_action(:bulk_cancel | :bulk_retry, ...)`.
  The latter receives the entire frozen command and must authorize every target.
  Native bulk and per-run policies remain authoritative. All host
  callbacks must return promptly; dispatch itself runs outside the LiveView.
  """
  @callback bulk_actions(access :: map()) :: [:cancel | :retry]

  @doc """
  Opt into instance-wide local worker controls with `[:set_capacity]`.
  Requires `authorize_action(:set_capacity, access, frozen_command)` returning
  `:ok`, plus native `:observe_capacity` and `:manage_capacity` authority.
  Grant only to instance administrators: the ceiling affects every tenant and
  workspace sharing the instance, regardless of the current workflow scope.
  """
  @callback capacity_actions(access :: map()) :: [:set_capacity]

  @doc """
  Separately opt into outstanding-operation admission controls with
  `[:set_outstanding_capacity]`. Authorize the frozen command via
  `authorize_action(:set_outstanding_capacity, access, command)` returning `:ok`.
  Require instance administration and native `:manage_outstanding_capacity` plus
  `:observe_capacity`. Existing queued reservations survive closing admission.
  Worker and bulk capabilities do not enable this control.
  """
  @callback outstanding_capacity_actions(access :: map()) :: [:set_outstanding_capacity]

  @doc """
  Opt into the instance-wide budget editor with `[:set_budget]`. Requires
  `authorize_action(:set_budget, access, frozen_command)` returning `:ok`, plus
  native `:observe_budget` and `:manage_budget` authority. Grant only to instance
  administrators. Disabled bypasses instance and workflow budget checks for new
  operations. Worker, admission and bulk capabilities do not enable this control.
  """
  @callback budget_actions(access :: map()) :: [:set_budget]

  @doc """
  Recheck current permission and authorize a server-built command. Gate commands
  omit `receipt_ref`: return `{:ok, receipt_ref}` backed by a host decision record
  bound to the full command and actor. Cancellation and outcome inspection return `:ok`. All other
  returns deny. Do not dispatch the command here; the dashboard uses the SDK.
  This callback must return promptly and be idempotent for the command ID.
  """
  @callback authorize_action(
              action ::
                :set_budget
                | :set_outstanding_capacity
                | :set_capacity
                | :bulk_cancel
                | :bulk_retry
                | :approve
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

  @doc """
  Optional host-authorized workspace catalog, refreshed on every dashboard read
  and action. Implement together with `resolve_target/2`. Return 1–50 unique
  opaque IDs (1–64 ASCII letters, digits, `_` or `-`) with UTF-8 labels (1–160
  bytes), and a default ID from the list. Only disclose targets visible to the
  current session. No engine or instance discovery is performed.
  """
  @callback navigation(session :: map()) ::
              {:ok, %{default: String.t(), targets: [%{id: String.t(), label: String.t()}]}}
              | {:error, term()}

  @doc """
  Resolve an opaque catalog ID using current host authority. Recheck membership
  and permission here; return the instance and complete context from trusted host
  configuration, never by converting the ID into an atom or native scope.
  The `workspace` query parameter selects a catalog entry, not authority.
  Unknown/revoked IDs and callback failures deny without default fallback.
  Both callbacks must return promptly. Existing resolve/1-only hosts retain
  their single-workspace behavior and reject explicit workspace selectors.
  """
  @callback resolve_target(session :: map(), target :: String.t()) ::
              {:ok, %{instance: GenServer.server(), context: map(), title: String.t()}}
              | {:error, term()}

  @optional_callbacks budget_actions: 1,
                      outstanding_capacity_actions: 1,
                      capacity_actions: 1,
                      bulk_actions: 1,
                      actions: 2,
                      authorize_action: 3,
                      artifact_links: 2,
                      navigation: 1,
                      resolve_target: 2
end
