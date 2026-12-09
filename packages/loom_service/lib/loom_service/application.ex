# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomService.Application do
  @moduledoc """
  Runs `Loom.Server.Service` with the dashboard as the whole release. When the server stops, because the
  database was lost for example, the release exits with an error status, so what
  supervises the process starts it again.
  """
  use Application

  @impl true
  def start(_, _) do
    case Loom.Server.Service.start_link(System.get_env(), &LoomService.Dashboard.start/1) do
      {:ok, server} ->
        watch(server)
        {:ok, server}

      {:error, reason} ->
        refuse(Loom.Server.Service.explain(reason))
    end
  rescue
    # A setting is missing or wrong: one line, not a crash report.
    error in ArgumentError -> refuse(Exception.message(error))
  end

  defp refuse(why) do
    IO.puts(:stderr, "Loom cannot start: " <> why)
    System.halt(1)
  end

  # Says why the process is about to exit, unless it was asked to.
  defp watch(server) do
    spawn(fn ->
      ref = Process.monitor(server)

      receive do
        {:DOWN, ^ref, _, _, _} ->
          unless match?({:stopping, _}, :init.get_status()) do
            IO.puts(
              :stderr,
              "Loom stopped: it lost its database, or its hold on this instance. Start it again; runs continue."
            )
          end
      end
    end)
  end
end
