# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Activity.LineBuffer do
  @moduledoc """
  Bounded UTF-8 line framing for process adapters. Complete lines (without newline)
  reach the synchronous callback. Lines exceeding 2048 bytes by default are withheld in full,
  including their tail, so secrets are never split into separately redacted records.
  Invalid UTF-8 is replaced with a notice. Callback errors disable further delivery
  and remain available in `buffer.error`; adapters choose how to report them.

  Structured adapters may set `:max_line_bytes` up to 65536 to parse a bounded
  provider envelope before selecting safe activity fields. This does not increase
  the native activity record limit. Never forward those larger raw lines as logs.
  """
  def new(callback, options \\ []) do
    limit = Keyword.get(options, :max_line_bytes, 2048)
    true = is_integer(limit) and limit in 1..65536
    %{callback: callback, tail: "", discarding: false, error: nil, max_line_bytes: limit}
  end

  def push(%{error: error} = buffer, _) when not is_nil(error), do: buffer
  def push(%{callback: nil} = buffer, _), do: buffer

  def push(buffer, bytes) do
    case :binary.match(bytes, "\n") do
      :nomatch ->
        accumulate(buffer, bytes)

      {offset, 1} ->
        part = binary_part(bytes, 0, offset)
        rest = binary_part(bytes, offset + 1, byte_size(bytes) - offset - 1)
        buffer |> accumulate(part) |> flush() |> push(rest)
    end
  end

  def finish(%{tail: "", discarding: false} = buffer), do: buffer
  def finish(buffer), do: flush(buffer)

  defp accumulate(%{discarding: true} = buffer, _), do: buffer

  defp accumulate(buffer, bytes) do
    if byte_size(buffer.tail) + byte_size(bytes) > buffer.max_line_bytes,
      do: %{buffer | tail: "", discarding: true},
      else: %{buffer | tail: buffer.tail <> bytes}
  end

  defp flush(%{error: error} = buffer) when not is_nil(error), do: buffer
  defp flush(%{callback: nil} = buffer), do: %{buffer | tail: "", discarding: false}

  defp flush(buffer) do
    text =
      cond do
        buffer.discarding -> "[output line withheld: exceeds #{buffer.max_line_bytes} bytes]"
        not String.valid?(buffer.tail) -> "[output line withheld: invalid UTF-8]"
        true -> buffer.tail
      end

    result =
      try do
        buffer.callback.(text)
      rescue
        _ -> {:error, :callback_failed}
      catch
        :exit, reason when reason == :shutdown -> exit(reason)
        :exit, {:shutdown, _} = reason -> exit(reason)
        _, _ -> {:error, :callback_failed}
      end

    error =
      case result do
        :ok -> nil
        {:ok, _} -> nil
        {:error, reason} -> reason
        _ -> :invalid_callback_result
      end

    %{buffer | tail: "", discarding: false, error: error}
  end
end
