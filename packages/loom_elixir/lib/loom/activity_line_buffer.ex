defmodule Loom.Activity.LineBuffer do
  @moduledoc """
  Bounded UTF-8 line framing for process adapters. Complete lines (without newline)
  reach the synchronous callback. Lines exceeding 2048 bytes are withheld in full,
  including their tail, so secrets are never split into separately redacted records.
  Invalid UTF-8 is replaced with a notice. Callback errors disable further delivery
  and remain available in `buffer.error`; adapters choose how to report them.
  """
  def new(callback), do: %{callback: callback, tail: "", discarding: false, error: nil}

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
    if byte_size(buffer.tail) + byte_size(bytes) > 2048,
      do: %{buffer | tail: "", discarding: true},
      else: %{buffer | tail: buffer.tail <> bytes}
  end

  defp flush(%{error: error} = buffer) when not is_nil(error), do: buffer
  defp flush(%{callback: nil} = buffer), do: %{buffer | tail: "", discarding: false}

  defp flush(buffer) do
    text =
      cond do
        buffer.discarding -> "[output line withheld: exceeds 2048 bytes]"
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
