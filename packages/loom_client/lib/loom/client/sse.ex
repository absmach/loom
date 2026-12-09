# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.SSE do
  @moduledoc false

  # This is the bounded Loom page protocol, not an arbitrary endless SSE stream.
  # The final metadata frame detects truncation and preserves filtered cursors.
  def decode(bytes, kind, cursor, limit) do
    with true <- String.valid?(bytes),
         normalized = String.replace(bytes, "\r\n", "\n"),
         true <- String.ends_with?(normalized, "\n\n"),
         {:ok, frames} <- frames(String.split(normalized, "\n\n", trim: true)),
         {:ok, page} <- page(frames, kind),
         true <- valid_page?(page, kind, cursor, limit) do
      {:ok, page}
    else
      _ -> {:error, %{reason: :invalid_response}}
    end
  end

  defp frames(blocks) do
    Enum.reduce_while(blocks, {:ok, []}, fn block, {:ok, result} ->
      fields =
        String.split(block, "\n") |> Enum.reject(&(&1 == "" or String.starts_with?(&1, ":")))

      pairs =
        Enum.map(fields, fn line ->
          case String.split(line, ":", parts: 2) do
            [key, value] -> {key, String.replace_prefix(value, " ", "")}
            [key] -> {key, ""}
          end
        end)

      data = for {"data", value} <- pairs, do: value

      if data == [] do
        {:cont, {:ok, result}}
      else
        names = for {key, _} <- pairs, key in ["event", "id"], do: key

        with true <- length(names) == length(Enum.uniq(names)),
             {:ok, decoded} when is_map(decoded) <- Jason.decode(Enum.join(data, "\n")) do
          {:cont, {:ok, [Map.new(pairs) |> Map.put("data", decoded) | result]}}
        else
          _ -> {:halt, :error}
        end
      end
    end)
    |> case do
      {:ok, frames} -> {:ok, Enum.reverse(frames)}
      _ -> :error
    end
  end

  defp page(frames, :events) do
    case Enum.split(frames, -1) do
      {events, [%{"event" => "loom_page", "data" => metadata}]} ->
        if Enum.all?(events, fn frame ->
             event = frame["data"]

             is_integer(event["sequence"]) and frame["id"] == to_string(event["sequence"]) and
               is_binary(event["type"]) and frame["event"] == event["type"] and
               frame["event"] != "loom_page"
           end),
           do: {:ok, Map.put(metadata, "events", Enum.map(events, & &1["data"]))},
           else: :error

      _ ->
        :error
    end
  end

  defp page([%{"event" => "loom_activity_page", "data" => page}], :activity), do: {:ok, page}
  defp page(_, _), do: :error

  defp valid_page?(page, kind, cursor, limit) do
    rows = page[if(kind == :events, do: "events", else: "entries")]
    next = page["next_cursor"]

    page["schema_version"] == 1 and
      (kind != :activity or (is_boolean(page["gap"]) and is_boolean(page["cursor_ahead"]))) and
      is_list(rows) and length(rows) <= limit and is_integer(next) and next >= cursor and
      next <= 9_007_199_254_740_991 and is_boolean(page["has_more"]) and
      Enum.reduce_while(rows, cursor, fn row, previous ->
        sequence = if is_map(row), do: row["sequence"]

        if is_integer(sequence) and sequence > previous and sequence <= next,
          do: {:cont, sequence},
          else: {:halt, false}
      end) != false
  end
end
