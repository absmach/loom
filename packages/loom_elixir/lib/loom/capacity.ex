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
end
