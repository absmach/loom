defmodule Loom.Authorization do
  @moduledoc """
  Host policy for every native command, read, execution and completion.

  Resolve current authority from the host's trusted context. Approval must verify
  its receipt against the exact gate, candidate, evidence and policy version.
  Only `:allow` grants access. Missing policy, exceptions and other returns deny.
  This synchronous callback must return promptly; it must not call back into the
  workflow owner while that owner is evaluating a command.
  """
  @callback authorize(action :: atom(), context :: map(), resource :: map(), options :: map()) ::
              :allow | :deny
end
