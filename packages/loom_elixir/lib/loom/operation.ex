defmodule Loom.Operation do
  @moduledoc """
  A host operation executed in a native supervised worker.

  Implement `execute/2`, then register the module under a binary name/version.
  Only read-only operations are admitted in this release. Options are trusted host
  configuration; operation input and output must be bounded JSON values.
  """
  @callback execute(envelope :: map(), options :: map()) :: map()

  @identity ~w(schema_version instance_id scope workflow_id task_id attempt_id operation_id generation input_digest)a

  @doc "Builds a correlated result. The engine still validates bounds and authority."
  def result(envelope, outcome, output, options \\ []) do
    Map.merge(Map.new(options), Map.take(envelope, @identity))
    |> Map.merge(%{outcome: outcome, output: output})
  end
end
