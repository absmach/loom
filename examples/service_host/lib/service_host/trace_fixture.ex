# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule ServiceHost.TraceFixture do
  @moduledoc false
  require Record
  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  def start do
    if path = System.get_env("LOOM_TRACE_FILE") do
      Application.put_env(:opentelemetry, :processors, [
        {:otel_batch_processor,
         %{
           exporter: {__MODULE__, path},
           scheduled_delay_ms: 20,
           max_queue_size: 128,
           exporting_timeout_ms: 500
         }}
      ])

      {:ok, _} = Application.ensure_all_started(:opentelemetry)
    end

    :ok
  end

  def init(path), do: {:ok, path}
  def shutdown(_), do: :ok

  def export(table, _, path) do
    # Qualification exporter: strict file cap, allowlisted correlation only.
    size =
      case File.stat(path) do
        {:ok, info} -> info.size
        _ -> 0
      end

    bytes =
      :ets.tab2list(table)
      |> Enum.map(fn s ->
        Jason.encode!(%{
          name: span(s, :name),
          trace: hex(span(s, :trace_id)),
          span: hex(span(s, :span_id)),
          parent: hex(span(s, :parent_span_id)),
          links: length(:otel_links.list(span(s, :links)))
        }) <> "\n"
      end)
      |> IO.iodata_to_binary()

    if size + byte_size(bytes) <= 262_144, do: File.write(path, bytes, [:append]), else: :ok
  end

  defp hex(n) when is_integer(n), do: Integer.to_string(n, 16) |> String.downcase()
  defp hex(_), do: nil
end
