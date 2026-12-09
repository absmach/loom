# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Budget do
  @moduledoc "Build revision-bound changes to the cumulative instance microunit ceiling."

  @doc "Use nil to disable new budget admission checks, preserving all accounting history."
  def change(snapshot, command_id, budget_microunits, reason) do
    %{
      schema_version: 1,
      command_id: command_id,
      expected_revision: snapshot.revision,
      budget_microunits: if(is_nil(budget_microunits), do: :null, else: budget_microunits),
      reason: reason
    }
  end
end
