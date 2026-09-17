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
  @optional_callbacks inspect: 2, cancel: 3

  @identity ~w(schema_version instance_id scope workflow_id task_id attempt_id operation_id generation input_digest)a

  @doc "Builds a correlated result. The engine still validates bounds and authority."
  def result(envelope, outcome, output, options \\ []) do
    Map.merge(Map.new(options), Map.take(envelope, @identity))
    |> Map.merge(%{outcome: outcome, output: output})
  end
end
