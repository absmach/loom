# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.Process do
  @moduledoc """
  Bounded local command execution. The Linux guard owns and reaps the entire
  process tree, including on owner/VM death. Commands are executable + argv.
  This is process cleanup, not a security sandbox for untrusted programs.
  """
  def run(command, args, options) do
    timeout = Map.fetch!(options, :timeout_ms)
    limit = Map.get(options, :max_output_bytes, 65_536)
    true = timeout > 0 and timeout <= 2_147_483_647 and limit > 0 and limit <= 16_777_216

    case System.find_executable(command) do
      nil -> {:error, %{reason: :executable_not_found, output: ""}}
      executable -> launch(executable, args, options, timeout, limit)
    end
  end

  defp launch(executable, args, options, timeout, limit) do
    guard = Path.join(:code.priv_dir(:loom_code), "loom_process_guard")
    cwd = Map.fetch!(options, :cwd)

    env =
      Map.get(options, :env, %{})
      |> Map.put("PWD", cwd)
      |> Enum.map(fn {key, value} -> {String.to_charlist(key), String.to_charlist(value)} end)

    previous = Process.flag(:trap_exit, true)

    try do
      port =
        Port.open({:spawn_executable, String.to_charlist(guard)}, [
          :binary,
          {:packet, 4},
          :exit_status,
          :use_stdio,
          {:cd, String.to_charlist(cwd)},
          {:env, env},
          {:args,
           Enum.map(
             [to_string(timeout), to_string(limit), executable | args],
             &String.to_charlist/1
           )}
        ])

      if callback = Map.get(options, :guard_pid_fun) do
        {:os_pid, pid} = Port.info(port, :os_pid)
        callback.(pid)
      end

      try do
        collect(
          port,
          [],
          previous,
          Loom.Activity.LineBuffer.new(Map.get(options, :on_output),
            max_line_bytes: Map.get(options, :max_line_bytes, 2048)
          )
        )
      after
        close(port)
      end
    after
      Process.flag(:trap_exit, previous)
    end
  end

  defp collect(port, chunks, previous, buffer) do
    receive do
      {^port, {:data, "P" <> _}} ->
        collect(port, chunks, previous, buffer)

      {^port, {:data, "D" <> bytes}} ->
        buffer = Loom.Activity.LineBuffer.push(buffer, bytes)
        command(port, "A")
        collect(port, [bytes | chunks], previous, buffer)

      {^port, {:data, "Xexit:0"}} ->
        finish({:ok, %{output: text(chunks), exit_status: 0}}, buffer)

      {^port, {:data, "Xexit:" <> status}} ->
        finish(
          {:error,
           %{reason: :nonzero_exit, exit_status: String.to_integer(status), output: text(chunks)}},
          buffer
        )

      {^port, {:data, "X" <> reason}} ->
        finish({:error, %{reason: reason, output: text(chunks)}}, buffer)

      {^port, {:exit_status, status}} ->
        finish(
          {:error, %{reason: :guard_failed, exit_status: status, output: text(chunks)}},
          buffer
        )

      {:EXIT, _, reason} when previous == false and reason != :normal ->
        command(port, "C")
        cleanup(port)
        exit(reason)

      {:EXIT, _, :normal} when previous == false ->
        collect(port, chunks, previous, buffer)
    end
  end

  defp finish({status, result}, buffer) do
    buffer = Loom.Activity.LineBuffer.finish(buffer)
    {status, if(buffer.error, do: Map.put(result, :activity_error, buffer.error), else: result)}
  end

  defp cleanup(port) do
    receive do
      {^port, {:data, "X" <> _}} -> :ok
      {^port, {:data, _}} -> cleanup(port)
      {^port, {:exit_status, _}} -> :ok
    end
  end

  defp command(port, data) do
    Port.command(port, data)
  rescue
    ArgumentError -> :ok
  end

  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp text(chunks) do
    bytes = chunks |> Enum.reverse() |> IO.iodata_to_binary()
    if String.valid?(bytes), do: bytes, else: "[non-UTF-8 process output]"
  end
end
