# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Mix.Tasks.Loom.Serve do
  use Mix.Task

  @shortdoc "Serve a folder of workflows: in memory for development, or durably"
  @moduledoc """
  Serve a folder of workflows to workers and applications.

      mix loom.serve --workflows DIR [--port 7070] [--skip-time]

  A local development server (`Loom.Server.Dev`): in memory, with a virtual clock and
  fixed tokens. `--workflows` (default `./workflows`) is the folder
  (`Loom.Server.Folder`). `--skip-time` jumps the virtual clock to the next timer
  whenever nothing is running.

      mix loom.serve --durable [--workflows DIR] [--port 4117]
      mix loom.serve --migrate

  The same folder on PostgreSQL, with the real clock and tokens from files
  (`Loom.Server.Service` lists the environment variables). `--workflows` and `--port`
  override `LOOM_WORKFLOWS` and `LOOM_HTTP_PORT`. `--migrate` creates or upgrades the
  database schema and exits; run it before the first start and for every upgrade. The
  `loom_service` package is the same server as a release and a Docker image.

  Stop it with Ctrl-C.
  """

  @impl true
  def run(args) do
    {opts, _, invalid} =
      OptionParser.parse(args,
        strict: [
          workflows: :string,
          port: :integer,
          skip_time: :boolean,
          durable: :boolean,
          migrate: :boolean
        ]
      )

    if invalid != [], do: Mix.raise("Unknown or malformed option: #{inspect(invalid)}")
    Mix.Task.run("app.start")

    cond do
      opts[:migrate] ->
        {:ok, version} = Loom.Server.Service.migrate!()
        Mix.shell().info("Loom schema #{version} is ready")

      opts[:durable] ->
        if opts[:skip_time], do: Mix.raise("--skip-time is for the development server")
        durable(opts)

      true ->
        dev(opts)
    end
  end

  defp durable(opts) do
    environment =
      System.get_env()
      |> then(&if(d = opts[:workflows], do: Map.put(&1, "LOOM_WORKFLOWS", expand(d)), else: &1))
      |> then(&if(p = opts[:port], do: Map.put(&1, "LOOM_HTTP_PORT", "#{p}"), else: &1))

    Process.flag(:trap_exit, true)

    case Loom.Server.Service.start_link(environment) do
      {:ok, server} ->
        Mix.shell().info("Loom is serving #{environment["LOOM_WORKFLOWS"]} durably")

        receive do
          {:EXIT, ^server, reason} -> Mix.raise("Loom stopped: #{inspect(reason)}")
        end

      {:error, reason} ->
        Mix.raise("Loom cannot start: " <> Loom.Server.Service.explain(reason, environment))
    end
  end

  defp expand(directory),
    do: Path.expand(directory, System.get_env("LOOM_DEV_CWD") || File.cwd!())

  defp dev(opts) do
    directory = expand(opts[:workflows] || "workflows")
    port = opts[:port] || 7070

    children =
      Loom.Server.Dev.children(
        workflows: directory,
        port: port,
        skip_time: opts[:skip_time] || false
      )

    {:ok, _} = Supervisor.start_link(children, strategy: :one_for_all)
    workflows = Loom.Server.Folder.load!(directory).workflows |> Map.keys() |> Enum.sort()

    Mix.shell().info("""
    Loom dev server at http://127.0.0.1:#{port}
      tokens: dev (application), dev-worker (workers)
      workflows: #{Enum.map_join(workflows, ", ", fn {n, v} -> "#{n}@#{v}" end)}
      clock: virtual#{if opts[:skip_time], do: ", skipping to the next timer when idle", else: " (POST /v1/dev/time/advance, /skip)"}
    LOOM_READY #{port}\
    """)

    Process.sleep(:infinity)
  end
end
