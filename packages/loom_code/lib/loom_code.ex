defmodule Loom.Code do
  @moduledoc """
  Elixir entry point for the Loom Code application.

  The existing coding runner is private to this package. Its repositories,
  coding agents, reviews and merges are not part of the generic Loom engine.
  The SDK's effectful-operation support must be qualified before this runner's
  Git-changing operations can migrate to the native workflow API.
  """
  defdelegate submit(objective), to: :loom_code_api
  defdelegate projects(), to: :loom_code_api
  defdelegate status(id), to: :loom_code_api
  defdelegate task(id), to: :loom_code_api
  defdelegate approve(id, actor), to: :loom_code_api
  defdelegate cancel(id, actor, reason), to: :loom_code_api
  defdelegate answer(id, answer, actor), to: :loom_code_api
  defdelegate acceptance(id), to: :loom_code_api
  defdelegate resolve_acceptance(id, round, action, actor), to: :loom_code_api
end
