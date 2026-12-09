# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Measurements do
  @moduledoc """
  Retained, unverified absolute counters for a single executing attempt.

  `report/2` accepts `schema_version: 1`, `status: :reported | :unknown |
  :not_applicable`, and `counters: [%{name: "input_tokens", unit: "tokens", value: 12}]`.
  Reported counters must be nonempty; other statuses require an empty list.
  At most 16 unique names, lowercase ASCII letters/digits/dot/underscore/hyphen
  (1–64 bytes), and nonnegative JSON-safe integer values are accepted.

  Supply one absolute report covering the attempt, not incremental updates. An
  identical report is idempotent; a different report permanently marks a conflict.
  Reports survive activity pruning, but remain subject to attempt/store lifecycle.
  Current `:report_measurements` authority is required on every write. This is
  independent of activity capture and never settles financial usage.
  """
  def report(options, report) do
    case Map.get(options, :loom_measurements) do
      callback when is_function(callback, 1) -> callback.(report)
      _ -> {:error, %{schema_version: 1, code: :measurements_disabled}}
    end
  rescue
    _ -> {:error, %{schema_version: 1, code: :measurement_callback_failed}}
  catch
    :exit, :shutdown -> exit(:shutdown)
    :exit, {:shutdown, _} = reason -> exit(reason)
    _, _ -> {:error, %{schema_version: 1, code: :measurement_callback_failed}}
  end
end
