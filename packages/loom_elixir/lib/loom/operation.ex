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

  @identity ~w(schema_version instance_id scope workflow_id task_id attempt_id operation_id generation input_digest)a

  @doc "Builds a correlated result. The engine still validates bounds and authority."
  def result(envelope, outcome, output, options \\ []) do
    Map.merge(Map.new(options), Map.take(envelope, @identity))
    |> Map.merge(%{outcome: outcome, output: output})
  end
end
