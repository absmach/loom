# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Stream do
  @moduledoc """
  A run's durable output stream: progress, partial results or model tokens for
  applications to show while the run works.

  Inside an embedded operation, `emit/3` appends one entry. Readers use
  `Loom.stream/4`, `GET /v1/runs/:run/stream` or the JavaScript client and resume with
  the last sequence they saw, so nothing emitted before they connect is lost.
  Batch tokens (for example every 100 ms) rather than emitting one entry per token:
  a run holds at most 20,000 entries and about 32 MiB, and each entry's data is at
  most 16 KiB of JSON.
  """

  @doc "Append `data` (JSON) on `channel` (1-64 bytes); returns `{:ok, %{sequence: n}}`."
  def emit(options, channel, data) do
    case Map.get(options, :loom_stream) do
      emit when is_function(emit, 2) -> emit.(channel, data)
      _ -> {:error, %{schema_version: 1, code: :stream_unavailable}}
    end
  end
end
