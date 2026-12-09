# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.Agent do
  @moduledoc """
  Plug in a coding agent without changing the engine. `request` contains a trusted
  worktree path, objective, plan and previous validation/review evidence. Plan
  returns `%{"plan" => text}`; review returns `%{"approved" => boolean,
  "feedback" => text}`; code returns a JSON map. Errors suspend the workflow
  because the agent may already have written files or incurred charges.
  """
  @callback execute(:plan | :code | :review, map(), map()) :: {:ok, map()} | {:error, term()}
end
