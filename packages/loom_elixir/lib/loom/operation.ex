# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Operation do
  @moduledoc """
  A host operation executed in a native supervised worker.

  Implement `execute/2`, then register the module under a binary name/version.
  Register an explicit effect: `:read_only`, `:billable`, `:idempotent_mutation`
  or `:uncertain_mutation`. Effect intents are flushed before invocation. Interrupted
  or unverifiable effects suspend the workflow and are never automatically retried.
  The host's `:complete` policy receives the envelope with a `:result` field for
  effects, and must verify receipts. Options are trusted host configuration; operation input and output must be bounded JSON values.
  When activity is enabled, options also contain the engine-owned `:loom_activity`
  callback. Use `Loom.Activity.emit/2` synchronously within this invocation.
  """
  @callback execute(envelope :: map(), options :: map()) :: map()

  @doc """
  Inspect the original operation using its persisted identity and generation.
  This optional callback must only look up existing work/evidence, never execute,
  resubmit or cancel it. It runs in a supervised job with a five-second timeout.
  Return a correlated result; final and safely retryable outcomes require a
  `receipt_ref`, verified by the host's separate `:reconcile_complete` policy.
  Unknown or still-running effects remain unresolved. Inspection never resumes
  the workflow. Hosts must version changes to adapter semantics/configuration.
  """
  @callback inspect(envelope :: map(), options :: map()) :: map()
  @doc """
  Request cancellation of the original external operation. The second argument
  contains the durable `command_id`. Never start replacement work. The host must
  fence late effect acceptance at its own effect boundary and verify final evidence
  in `:cancel_effect_complete`. A request or timeout is not proof of cancellation.
  The callback is bounded to five seconds and never repeated automatically, including
  after restart; use `inspect/2` to resolve a lost response. `:cancelled` requires a
  receipt proving the effect can no longer commit, not merely a sent stop signal.
  """
  @callback cancel(map(), map(), map()) :: map()
  @doc """
  Submit the original intent to a host-owned executor. Enable with `dispatch: :submit`
  in the operation registry; `:execute` remains the default. This callback runs in a
  supervised job bounded to five seconds and the original deadline. It must use the
  original operation ID/generation as the host's idempotency key and never create
  replacement work on an ambiguous response. The engine never automatically repeats it.

  Return the correlated result schema with `remote_ref` and `receipt_ref` for confirmed
  outcomes, including `:running`. The separate `:submit_operation` and `:submit_complete`
  permissions authorize dispatch and verify the response. Unknown responses may omit
  those references. The engine retains verified references privately; `inspect/2` and
  `cancel/3` receive them as `options.loom_remote_ref`, or must resolve the original
  identity when the response was lost. A different returned reference is rejected.
  References must be opaque IDs, not credentials or bearer URLs.

  A running acknowledgement suspends the workflow for explicit inspection. It does
  not trigger automatic polling, remote cancellation, retries or downstream work.
  Local slot release and job timeout do not prove remote execution stopped.
  """
  @callback submit(map(), map()) :: map()
  @optional_callbacks execute: 2, submit: 2, inspect: 2, cancel: 3

  @identity ~w(schema_version instance_id scope workflow_id task_id attempt_id operation_id generation input_digest)a

  @doc """
  Builds a correlated result. Optional `usage_microunits` is a nonnegative integer.
  For a budgeted attempt, terminal usage requires a receipt and fresh host
  `:settle_usage` verification. Missing or rejected usage keeps the reservation;
  operation completion alone never means zero usage.

  Optional `progress: %{candidate_digest: sha256, progress_digest: sha256,
  decision: :repair | :satisfied}` supplies host evidence for a declared downstream
  repair step. A completed source result needs a receipt and fresh host `:repair`
  authorization before the engine consumes this evidence. Fingerprints describe
  host-defined domain progress; they do not authorize retry of unknown effects.

  Optional `retryable: false` on a `:failed` result makes the failure final even
  when the step declares an automatic `retry` policy, for example after input
  validation fails. It never makes an uncertain outcome retryable. Optional
  `retry_after_ms` (0–86,400,000), such as a provider's `Retry-After`, sets a
  minimum delay before that retry.
  """
  def result(envelope, outcome, output, options \\ []) do
    Map.merge(Map.new(options), Map.take(envelope, @identity))
    |> Map.merge(%{outcome: outcome, output: output})
  end
end
