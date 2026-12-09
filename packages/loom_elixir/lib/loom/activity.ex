# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Activity do
  @moduledoc """
  Opt-in, bounded activity emitted synchronously by the executing operation.

  Hosts configure `activity: %{module: Redactor, options: %{}}` on the instance.
  `Redactor.redact(record, options)` must return `{:ok, safe_record}` or `:drop`.
  Failures deny capture. The host must remove secrets and private model reasoning
  before storage, including from metadata. Supply complete logical records; never
  split a secret across records and expect a stateless redactor to reconstruct it.

  Records have `schema_version: 1`, `kind: :log | :event`,
  `level: :debug | :info | :warning | :error`, UTF-8 `text` (up to 2048 bytes) and
  optional JSON `metadata`. The whole record is limited to 4096 encoded bytes.
  Provider/model/tool names are host metadata, not engine enums.

  The dashboard optionally interprets JSON metadata `execution` version 1 for
  agent/model/tool event summaries and individual reported token counts. See
  `docs/archive/design/model-activity.md` for that host-owned convention. Reports
  are unverified, retained only with activity, and never settle budget usage.

  Only the current worker may use the injected callback, during `execute/2`.
  Native `:activity_append` authorization runs on every append. Calls are
  synchronous: producers must wait for the result; there is no unbounded queue.
  The last 64 records are retained separately from snapshots. Capture stops at
  1024 records per attempt. Errors never silently become successful capture.
  """
  @callback redact(map(), map()) :: {:ok, map()} | :drop

  def emit(options, record) do
    case Map.get(options, :loom_activity) do
      callback when is_function(callback, 1) -> callback.(record)
      _ -> {:error, %{schema_version: 1, code: :activity_disabled}}
    end
  end
end
