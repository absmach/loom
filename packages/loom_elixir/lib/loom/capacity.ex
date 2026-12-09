# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Capacity do
  @moduledoc "Build an exact revision-bound command for the shared local worker ceiling."

  def change(snapshot, command_id, max_workers, reason) do
    %{
      schema_version: 1,
      command_id: command_id,
      expected_revision: snapshot.revision,
      max_workers: max_workers,
      reason: reason
    }
  end

  @doc "Build an outstanding-operation admission change. Use nil for unlimited."
  def outstanding_change(snapshot, command_id, max_outstanding, reason) do
    %{
      schema_version: 1,
      command_id: command_id,
      expected_revision: snapshot.revision,
      max_outstanding: if(is_nil(max_outstanding), do: :null, else: max_outstanding),
      reason: reason
    }
  end
end
