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
