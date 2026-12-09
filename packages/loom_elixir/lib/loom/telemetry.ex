# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Telemetry do
  @moduledoc """
  Authorized Prometheus text exposition for Loom's opt-in native API telemetry.
  The host owns the scrape endpoint, authentication, TLS and scrape schedule.
  No server, exporter process, callback or metrics dependency is started by Loom.
  Labels are fixed API category/operation/outcome values; tenant, workflow, actor,
  operation registry names, error text and payloads are never included.
  """

  @doc "Content type for the supported Prometheus text format."
  def content_type, do: "text/plain; version=0.0.4; charset=utf-8"

  @doc "Read current native authority and return an exposition, or an error without samples."
  def prometheus(instance, context) do
    case Loom.telemetry(instance, context) do
      {:ok, %{status: :available} = view} -> {:ok, format(view)}
      {:ok, %{status: status}} -> {:error, %{schema_version: 1, code: status}}
      error -> error
    end
  end

  @doc """
  Workflow state for the caller's scope as Prometheus gauges, built only from
  authorized queries (`aggregate/3` with execution, and `attention/3`):

    * `loom_runs{status}`: runs created in the trailing `:window_ms`
      (default 86,400,000) by current status.
    * `loom_run_terminal_duration_seconds{stat}`: mean and max for those runs that finished.
    * `loom_operation_steps{operation,operation_version,status}`: their operation steps.
    * `loom_local_workers{state}`: active and queued local workers, when visible.
    * `loom_attention_issues{kind}`: current unresolved issues across all creation dates.

  Operation names come from the host registry. `:scan_limit` bounds the run scan
  as for `aggregate/3`; any error returns `{:error, _}` and no partial samples.
  The host owns the scrape endpoint and its authentication.
  """
  def workflow_prometheus(instance, context, options \\ []) do
    now = System.os_time(:millisecond)
    window = Keyword.get(options, :window_ms, 86_400_000)

    query =
      [
        created_from_unix_ms: max(0, now - window),
        created_before_unix_ms: now + 1,
        include_execution: true
      ] ++ Keyword.take(options, [:scan_limit])

    with {:ok, aggregate} <- Loom.aggregate(instance, context, query),
         {:ok, attention} <- Loom.attention(instance, context, limit: 1) do
      {:ok, workflow_format(aggregate, attention, window)}
    end
  end

  defp workflow_format(aggregate, attention, window) do
    duration = aggregate.terminal_duration
    execution = Map.get(aggregate, :execution, %{})
    local = Map.get(execution, :local, %{})

    [
      gauge("loom_runs", "Runs created in the trailing #{window} ms window, by current status."),
      for {status, count} <- Enum.sort(aggregate.by_status) do
        sample("loom_runs", [status: status], count)
      end,
      gauge("loom_run_terminal_duration_seconds", "Duration of finished runs in the window."),
      for {stat, key} <- [mean: :mean_ms, max: :max_ms], is_integer(duration[key]) do
        sample("loom_run_terminal_duration_seconds", [stat: stat], seconds(duration[key], 3))
      end,
      gauge("loom_operation_steps", "Operation steps of runs in the window, by status."),
      for op <- Map.get(execution, :operations, []), {status, count} <- Enum.sort(op.by_status) do
        sample(
          "loom_operation_steps",
          [operation: op.operation, operation_version: op.operation_version, status: status],
          count
        )
      end,
      gauge("loom_local_workers", "Local worker slots in use or queued, when visible."),
      for state <- [:active, :queued], is_integer(local[state]) do
        sample("loom_local_workers", [state: state], local[state])
      end,
      gauge("loom_attention_issues", "Current unresolved issues by kind."),
      for {kind, count} <- Enum.sort(attention.counts), is_integer(count) do
        sample("loom_attention_issues", [kind: kind], count)
      end
    ]
    |> IO.iodata_to_binary()
  end

  defp gauge(name, help), do: ["# HELP ", name, " ", help, "\n# TYPE ", name, " gauge\n"]

  defp sample(name, labels, value) do
    pairs = Enum.map_join(labels, ",", fn {k, v} -> "#{k}=\"#{escape(to_string(v))}\"" end)
    [name, "{", pairs, "} ", to_string(value), "\n"]
  end

  # Prometheus text format label escaping for host-supplied operation names.
  defp escape(value),
    do:
      value
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("\n", "\\n")

  defp format(view) do
    [
      "# HELP loom_telemetry_started_at_seconds Instance telemetry start time.\n",
      "# TYPE loom_telemetry_started_at_seconds gauge\n",
      "loom_telemetry_started_at_seconds ",
      seconds(view.started_at_unix_ms, 3),
      "\n",
      "# HELP loom_api_requests_total Validated API calls that returned or raised.\n",
      "# TYPE loom_api_requests_total counter\n",
      Enum.map(view.series, fn row ->
        for {outcome, count} <- [
              ok: row.ok_count,
              error: row.error_count,
              exception: row.exception_count
            ] do
          [
            "loom_api_requests_total{",
            labels(row),
            ",outcome=\"",
            Atom.to_string(outcome),
            "\"} ",
            Integer.to_string(count),
            "\n"
          ]
        end
      end),
      "# HELP loom_api_duration_seconds Validated API duration including current authority checks.\n",
      "# TYPE loom_api_duration_seconds histogram\n",
      Enum.map(view.series, fn row ->
        [
          Enum.map(row.duration_buckets, fn bucket ->
            bound = if bucket.le_us == :infinity, do: "+Inf", else: seconds(bucket.le_us, 6)

            [
              "loom_api_duration_seconds_bucket{",
              labels(row),
              ",le=\"",
              bound,
              "\"} ",
              Integer.to_string(bucket.count),
              "\n"
            ]
          end),
          [
            "loom_api_duration_seconds_sum{",
            labels(row),
            "} ",
            seconds(row.duration_sum_us, 6),
            "\n"
          ],
          [
            "loom_api_duration_seconds_count{",
            labels(row),
            "} ",
            Integer.to_string(row.count),
            "\n"
          ]
        ]
      end)
    ]
    |> IO.iodata_to_binary()
  end

  # Only native fixed labels reach this formatter; no caller-supplied label values.
  defp labels(row), do: "category=\"#{row.category}\",operation=\"#{row.operation}\""

  defp seconds(value, digits) do
    scale = Integer.pow(10, digits)

    "#{div(value, scale)}.#{String.pad_leading(Integer.to_string(rem(value, scale)), digits, "0")}"
  end
end
