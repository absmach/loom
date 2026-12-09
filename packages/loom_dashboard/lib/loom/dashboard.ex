# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard do
  @moduledoc """
  LiveView dashboard for a host-owned Loom instance. Actions are opt-in.

  Implement `resolve/1` in your host integration module. Resolve the current actor,
  scope and instance from the signed host session. This is called again on reads;
  never trust URL parameters as actor/tenant/instance configuration.

  Any error denies. `{:error, {:sign_in, path}}` says the session has ended: an open
  page then goes to that root-relative path of the host instead of showing a refusal.
  """
  @callback resolve(session :: map()) ::
              {:ok, %{instance: GenServer.server(), context: map(), title: String.t()}}
              | {:error, term()}

  @doc "Optional UI capability hints. Native authorization remains authoritative."
  @callback actions(access :: map(), snapshot :: map()) :: [
              :approve
              | :reject
              | :cancel
              | :pause
              | :unpause
              | :rewind
              | :resolve_step
              | :reschedule_timer
              | :score_run
              | :answer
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

  `:cancel`, `:pause` and `:unpause` here also offer acting on every run the
  list's filters select (`Loom.bulk_select/3`), after a preview, authorized with
  `authorize_action(:bulk_select, access, command)`.
  """
  @callback bulk_actions(access :: map()) :: [:cancel | :retry | :pause | :unpause]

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
  Separately opt into schedules with `:read`, plus any of `:create_schedule`,
  `:set_schedule`, `:trigger_schedule`. Mutation hints require `authorize_action/3`.
  Native schedule and workflow permissions remain mandatory. Legacy hosts do not
  poll schedules. Return `[:read]` for a read-only schedule page.
  """
  @callback schedule_actions(access :: map()) :: [
              :read | :create_schedule | :set_schedule | :trigger_schedule
            ]

  @doc """
  Host-approved immutable templates for paused creation. Return `{:ok, templates}`
  with at most 20 unique UTF-8 IDs, labels, definitions and JSON inputs:
  `%{id: id, label: label, definition: definition, input: input}`. The complete
  catalog is bounded to 256 KiB. Resolve current template access, return promptly,
  and do not dispatch work. Frozen template content is compared again before
  confirmation and inside the asynchronous worker; changes require a new preview.
  """
  @callback schedule_templates(access :: map()) :: {:ok, [map()]} | {:error, term()}

  @doc """
  Recheck current permission and authorize a server-built command. Gate commands
  omit `receipt_ref`: return `{:ok, receipt_ref}` backed by a host decision record
  bound to the full command and actor. Cancellation and outcome inspection return `:ok`. All other
  returns deny. Do not dispatch the command here; the dashboard uses the SDK.
  This callback must return promptly and be idempotent for the command ID.
  """
  @callback authorize_action(
              action ::
                :create_schedule
                | :set_schedule
                | :trigger_schedule
                | :set_budget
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
  Optional bounded product evidence for a currently authorized exact attempt.
  Return `{:ok, %{schema_version: 1, target: target, panels: panels}}`. Target must
  echo workflow_id/step_id/attempt_id exactly. Up to six uniquely identified panels
  use :facts, :checks, :text or :diff; the full JSON report is at most 32 KiB.
  Facts/checks have at most 20 rows. Text/diffs are UTF-8, at most 16 KiB/400 lines,
  with an explicit truncated boolean. Check status is :passed, :failed or :unknown.
  See the package README for exact field shapes. No raw HTML or renderer modules
  are accepted. The host owns artifact permission, safe display/redaction and
  repository lookup; callback errors or mismatched identities clear old evidence.
  Called synchronously on refresh: return promptly, using immutable cached artifacts
  when expensive extraction is needed. Missing callback hides the section.
  """
  @callback attempt_inspection(access :: map(), target :: map()) ::
              {:ok, map()} | {:error, term()}

  @doc """
  List host-owned artifacts for an authorized workflow/step/attempt identity.
  Return at most 20 maps with a UTF-8 `label` (1–160 bytes) and a root-relative
  `path` (1–2048 bytes). This synchronous callback must return promptly, enforce
  artifact-specific permissions and bind its catalog lookup to the supplied
  access and full target. Return `{:ok, []}` when no artifacts are available.

  Optional `status` defaults to `:available`; available entries may include
  `byte_size` (nonnegative JSON-safe integer) and `sha256` (64 lowercase hex digits).
  `:omitted`, `:expired` and `:unavailable` entries must omit path and file metadata.
  Apply current authorization before disclosing any status or metadata. The host
  owns status truth and expiry; the dashboard does not infer either from a URL.

  Paths must lead to host endpoints that resolve the current session and recheck
  native attempt access plus artifact permissions on every request. A rendered
  link is not authorization. Do not return credentials, filesystem paths or
  external/signed object-store URLs; the host endpoint owns byte delivery,
  redaction, retention and any authorized storage redirect.
  """
  @callback artifact_links(
              access :: map(),
              target :: %{workflow_id: String.t(), step_id: String.t(), attempt_id: String.t()}
            ) :: {:ok, [map()]} | {:error, term()}

  @doc """
  Optional accounting documents for an exact attempt, with the same bounded link,
  authorization, redaction and local delivery contract as `artifact_links/2`.
  Native `usage_history` exposes receipt SHA-256 fingerprints, never private
  receipt references or free-form correction reasons. Hosts may link authorized
  receipt bodies or redacted accounting exports and must label their scope honestly.
  Recheck native attempt access and document policy at download time; links grant
  no authority. This callback must not perform settlement or correction commands.
  """
  @callback usage_receipt_links(access :: map(), target :: map()) ::
              {:ok, [map()]} | {:error, term()}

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

  @doc "Optional public summary columns offered by the Runs column chooser; unknown IDs are ignored."
  @callback run_columns(access :: map()) :: [String.t()]

  @doc """
  Optional public administration catalog for `:settings`, `:organization` or
  `:webhooks`. Recheck the current actor and scope on every read. Return only
  display-safe metadata, never credentials, signing keys or authority references.
  Entries have `id`, `label`, and `details` (a list of `%{label: ..., value: ...}`).
  Optional `status` and a same-origin `path` link to the host's authenticated editor.
  The optional catalog `manage_path` links to host-owned creation or administration.
  Up to 100 entries and 16 details per entry are accepted, within 128 KiB.
  Omitted callbacks render an explicit unconfigured state; failures clear old data.
  This read callback must return promptly and must not mutate configuration.
  """
  @callback administration(access :: map(), section :: :settings | :organization | :webhooks) ::
              {:ok, map()} | {:error, term()}
  @doc """
  Apply a reviewed administration command. Validate current authority, expected
  revision and every field; atomically persist the mutation and deduplicated
  command receipt. Webhook creation fields include a server-selected template
  digest binding both definition and input. Reject a changed template.
  `{:error, :unavailable}` means the outcome may be unknown; the UI permits an
  explicit retry of the identical command. Do not return credentials in receipts.
  """
  @callback administration_command(access :: map(), section :: atom(), command :: map()) ::
              {:ok, map()} | {:error, term()}

  @optional_callbacks administration_command: 3,
                      administration: 2,
                      run_columns: 1,
                      attempt_inspection: 2,
                      schedule_actions: 1,
                      schedule_templates: 1,
                      budget_actions: 1,
                      outstanding_capacity_actions: 1,
                      capacity_actions: 1,
                      bulk_actions: 1,
                      actions: 2,
                      authorize_action: 3,
                      artifact_links: 2,
                      usage_receipt_links: 2,
                      navigation: 1,
                      resolve_target: 2
end
