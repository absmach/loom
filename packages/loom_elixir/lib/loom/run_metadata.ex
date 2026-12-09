# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.RunMetadata do
  @moduledoc """
  A run's mutable metadata from inside an embedded operation: a small JSON object
  (progress, phase, counters) that applications read in the run's projection
  (`metadata`) while it runs. The last write wins and nothing is journaled, so a
  step that runs again writes again. See `Loom.update_metadata/3` for the limits.
  """

  @doc "Set `key` to a JSON `value`."
  def set(options, key, value), do: update(options, [%{op: "set", key: key, value: value}])

  @doc "Delete `key`."
  def delete(options, key), do: update(options, [%{op: "delete", key: key}])

  @doc "Apply 1..32 `%{op: \"set\" | \"delete\", key:, value:}` updates in order, atomically."
  def update(options, updates) do
    case Map.get(options, :loom_metadata) do
      update when is_function(update, 1) -> update.(updates)
      _ -> {:error, %{schema_version: 1, code: :metadata_unavailable}}
    end
  end
end
