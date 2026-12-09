# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Span do
  @moduledoc """
  Explicit, host-redacted model/tool timing for the current executing attempt.

  `start/4` records a producer wall-clock start and returns a handle. Pass a handle
  as `parent: handle` to establish a parent within the same attempt. `finish/3`
  reports a complete snapshot with its end and outcome. Reports are unverified
  observations; they do not complete operations, report tokens, or settle charges.

  Capture uses `Loom.Activity` authorization, owner-process restrictions and host
  redaction. The redactor must approve the complete `metadata["loom_span"]`
  snapshot. Capture errors are returned to the producer, never silently accepted.
  No provider payload, arguments, response, or exception text is copied.

  Up to 64 spans and eight parent levels are retained per attempt, separately
  from the last 64 activity records, but within activity's 1024-record capture
  budget. Use `Loom.spans/6` to read them. A missing finish remains unknown, even
  after the attempt ends. IDs, parent, kind, label and start cannot be corrected;
  a terminal snapshot cannot be replaced. Only identical reports are replayable.
  """
  @enforce_keys [:report]
  defstruct [:report]

  def start(options, kind, name, attributes \\ []) do
    parent = Keyword.get(attributes, :parent)
    parent_id = if match?(%__MODULE__{}, parent), do: id(parent), else: :null

    if kind in [:model, :tool] and (is_nil(parent) or match?(%__MODULE__{}, parent)) and
         Keyword.keys(attributes) -- [:parent] == [] do
      report = %{
        "schema_version" => 1,
        "span_id" => Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
        "parent_span_id" => parent_id,
        "kind" => Atom.to_string(kind),
        "name" => name,
        "clock" => "producer_unix_ms",
        "status" => "running",
        "started_at_unix_ms" => System.os_time(:millisecond),
        "finished_at_unix_ms" => :null
      }

      case report(options, report) do
        {:ok, _} -> {:ok, %__MODULE__{report: report}}
        error -> error
      end
    else
      invalid()
    end
  end

  def id(%__MODULE__{report: report}), do: report["span_id"]

  def finish(options, %__MODULE__{report: report}, outcome \\ :completed) do
    if outcome in [:completed, :failed, :cancelled] do
      report(options, %{
        report
        | "status" => Atom.to_string(outcome),
          "finished_at_unix_ms" => System.os_time(:millisecond)
      })
    else
      invalid()
    end
  end

  @doc """
  Reports an explicit version 1 JSON span snapshot from an instrumented producer.

  `clock` is `producer_unix_ms` for producer timestamps, or
  `adapter_observed_unix_ms` for adapter observation of lifecycle events. The latter
  includes delivery/buffering and must not be presented as provider execution time.
  """
  def report(options, snapshot) do
    if :loom_spans.valid(snapshot) do
      result =
        Loom.Activity.emit(options, %{
          schema_version: 1,
          kind: :event,
          level: :info,
          text: "Recorded span snapshot.",
          metadata: %{"loom_span" => snapshot}
        })

      case result do
        {:ok, %{span_recorded: true}} -> result
        {:ok, _} -> {:error, %{schema_version: 1, code: :span_withheld}}
        error -> error
      end
    else
      invalid()
    end
  end

  defp invalid, do: {:error, %{schema_version: 1, code: :invalid_span}}
end
