# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.ProcessTest do
  use ExUnit.Case, async: true
  alias Loom.Code.Process, as: Command

  defp options, do: %{cwd: System.tmp_dir!(), timeout_ms: 2000, max_output_bytes: 1024}

  test "captures output and enforces output and time limits" do
    assert {:ok, %{output: "hello", exit_status: 0}} = Command.run("printf", ["hello"], options())

    assert {:error, %{reason: "output_limit"}} =
             Command.run("sh", ["-c", "yes output"], options())

    assert {:error, %{reason: "timeout"}} =
             Command.run("sleep", ["10"], %{options() | timeout_ms: 50})
  end

  test "streams complete lines before process completion and reports capture errors" do
    parent = self()

    task =
      Task.async(fn ->
        Command.run(
          "python3",
          [
            "-c",
            "import sys,time; sys.stdout.write('sec'); sys.stdout.flush(); time.sleep(.1); print('ret', flush=True); time.sleep(.3); print('done')"
          ],
          Map.put(options(), :on_output, fn line ->
            send(parent, {:line, line})
            :ok
          end)
        )
      end)

    assert_receive {:line, "secret"}, 1000
    assert Task.yield(task, 0) == nil
    assert {:ok, %{output: "secret\ndone\n"}} = Task.await(task)
    assert_receive {:line, "done"}

    assert {:ok, %{activity_error: :forbidden}} =
             Command.run(
               "printf",
               ["line\n"],
               Map.put(options(), :on_output, fn _ -> {:error, :forbidden} end)
             )
  end

  test "owner kill tears down descendants, including detached processes" do
    path = Path.join(System.tmp_dir!(), "loom-child-#{System.unique_integer([:positive])}")
    parent = self()

    script =
      "import os, time\npid = os.fork()\nif pid == 0:\n os.setsid()\n open(#{inspect(path)}, 'w').write(str(os.getpid()))\n time.sleep(60)\nelse:\n time.sleep(60)\n"

    {owner, monitor} =
      spawn_monitor(fn ->
        Command.run(
          "python3",
          ["-c", script],
          Map.merge(options(), %{
            timeout_ms: 60_000,
            guard_pid_fun: fn pid -> send(parent, {:guard, pid}) end
          })
        )
      end)

    try do
      assert_receive {:guard, guard}, 2000
      wait(fn -> File.exists?(path) and File.read!(path) != "" end)
      child = path |> File.read!() |> String.to_integer()
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}
      wait(fn -> not File.exists?("/proc/#{guard}") end)
      refute File.exists?("/proc/#{child}")
    after
      if Process.alive?(owner), do: Process.exit(owner, :kill)
      File.rm(path)
    end
  end

  test "normal shutdown waits for guard cleanup" do
    parent = self()

    owner =
      spawn_link(fn ->
        Command.run(
          "sleep",
          ["60"],
          Map.merge(options(), %{
            timeout_ms: 60_000,
            guard_pid_fun: fn pid -> send(parent, {:guard, pid}) end
          })
        )
      end)

    assert_receive {:guard, guard}, 2000
    Process.unlink(owner)
    monitor = Process.monitor(owner)
    Process.exit(owner, :shutdown)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :shutdown}, 4000
    wait(fn -> not File.exists?("/proc/#{guard}") end)
  end

  defp wait(fun, count \\ 400)
  defp wait(_, 0), do: flunk("process cleanup timed out")

  defp wait(fun, count) do
    unless fun.() do
      Process.sleep(10)
      wait(fun, count - 1)
    end
  end
end
