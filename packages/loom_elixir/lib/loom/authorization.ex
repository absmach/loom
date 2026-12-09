# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Authorization do
  @moduledoc """
  Host policy for every native command, read, execution and completion.

  Resolve current authority from the host's trusted context. Approval must verify
  its receipt against the exact gate, candidate, evidence and policy version.
  Only `:allow` grants access. Missing policy, exceptions and other returns deny.
  `:correlate_session` additionally authorizes an optional submission session
  namespace/ID against the host-built full command, including replay. Membership
  grants no authority; session queries require `:list` and `:read` on each member.
  For `:correct_usage`, verify the correction receipt against `resource.command`,
  `resource.envelope`, `resource.original_usage_microunits` and
  `resource.original_receipt_ref`, as well as the current actor and scope. This
  authority is separate from `:settle_usage` and is checked again on command replay.
  `:report_attempt` accepts late/corrected unverified measurements and durable
  identities. Its resource contains `command` and the exact public `attempt`
  evidence. Authorize the host producer, scope and target on every call, including
  duplicate replay. This does not grant reads, financial correction or settlement.
  The report ledger is read with ordinary workflow `:read` authority.
  `:observe_capacity` grants visibility of shared local worker and outstanding-operation limits, with
  `%{instance_id: id}` as its resource. It does not grant access to other runs;
  execution cohort counts still require `:list` and per-workflow `:read`.
  `:manage_capacity` changes the shared local worker ceiling for every scope in
  the instance. Its resource is `%{instance_id: id, command: exact_command}`;
  require instance administration authority, not merely tenant workflow access.
  It is checked inside the capacity owner before commit and on every replay.
  `:observe_capacity` also permits current revision/limit reads and creator-bound
  capacity receipt reads in the current scope; it does not grant changes.
  `:manage_outstanding_capacity` separately changes the shared outstanding-operation
  admission ceiling. It receives `%{instance_id: id, command: exact_command}` and
  requires instance administration authority. Local worker management does not
  grant it. `:observe_capacity` permits its current state and creator/scoped receipts.
  Capacity policy callbacks must not call back into that capacity owner.
  `:observe_executors` grants access to the host's inventory collection for the exact
  context scope, with `%{instance_id: id}` as resource. Each row additionally requires
  `:observe_executor` with `%{instance_id: id, executor_id: id, scope: scope}`. This
  includes reported shared executor health/capacity; it grants no workflow access.
  `:observe_telemetry` grants instance-wide API counters and latency histograms,
  with `%{instance_id: id}` as resource. It includes calls from every scope and
  rejected commands; scope-specific workflow read permission does not imply this
  administrative permission. The result contains no workflow or actor identifiers.
  `:bulk_cancel` receives the entire frozen batch command before binding and before
  each pending item. Each dispatch also requires the usual `:cancel` permission.
  `:bulk_retry` receives its complete frozen retry batch at the same boundaries;
  each item still needs `:retry` permission and verified retry-safe evidence. Bulk
  authority does not replace the existing admission, dispatch or worker checks.
  `:child_start` receives `%{workflow_id: parent, step: step}` before a journaled
  step's `spawn` starts a run, with `detached: true` added for a detached run;
  the run's submission is then authorized as `:submit`.
  `:bulk_select` receives the complete search-selected batch command (its
  `operation` and `selection`) before the search and before each pending item;
  each item still needs that operation's own permission (`:cancel`, `:pause`,
  `:unpause`, `:resume`, `:retry`, `:signal` for a message, or `:read` and
  `:submit` for a rewind). `Loom.bulk_preview/3` needs `:list` and `:read`, like a list.
  `:read_bulk` receives `%{schema_version: 1, command_id: id}` and permits reading
  only the creating actor's batch in the current scope. Batch responses recheck
  per-workflow `:read`; revoked or missing workflows have withheld outcomes.
  Schedule management uses `:manage_schedules` with instance/scope/schedule ID,
  action and the full create/set command. `:trigger_schedule` separately authorizes
  the exact manual command. `:run_schedule` authorizes each automatic occurrence
  with its exact generated submission. Both still require normal `:submit` and
  operation authority. Automatic runs use the creating actor's stored context;
  resolve current grants, never treat its authority reference as a permanent grant.
  `:list_schedules` permits a scoped catalog; every row also needs `:read_schedule`.
  `:read_schedule` permits state/history and the creating actor's scoped command
  receipts. Occurrence workflow links additionally require ordinary `:read`.
  Schedule callbacks must not reenter the instance recovery owner.
  `:observe_authoring` permits the bounded operation catalogue for this scope;
  each entry also requires `:observe_operation` with instance_id, scope, operation
  and operation_version. `:observe_workflow_definition` also governs the service's
  registered workflow summaries, with name and definition_version. These read
  permissions never grant submission, execution or access to private options.
  This synchronous callback must return promptly; it must not call back into the
  workflow owner while that owner is evaluating a command.
  """
  @callback authorize(action :: atom(), context :: map(), resource :: map(), options :: map()) ::
              :allow | :deny

  @doc """
  Every action the engine asks a policy about. Test a policy that grants by name
  against it, to see what a new version of Loom asks that the policy has not decided.
  """
  def actions, do: :loom_authorization.actions()
end
