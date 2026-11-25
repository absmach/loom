defmodule Mix.Tasks.Loom.Serve do
  use Mix.Task

  @shortdoc "Run a local Loom development server (in memory, virtual time)"
  @moduledoc """
  Run a local development server for workers and applications: see `Loom.Server.Dev`.

      mix loom.serve --workflows DIR [--port 7070] [--skip-time]

  `--workflows` (default `./workflows`) holds workflow-v1 definitions (`*.json`) and
  an optional `operations.json` of effects. `--skip-time` jumps the virtual clock
  to the next timer whenever nothing is running. Stop it with Ctrl-C.
  """

  @impl true
  def run(args) do
    {opts, _, invalid} =
      OptionParser.parse(args, strict: [workflows: :string, port: :integer, skip_time: :boolean])

    if invalid != [], do: Mix.raise("Unknown or malformed option: #{inspect(invalid)}")
    Mix.Task.run("app.start")

    directory =
      Path.expand(opts[:workflows] || "workflows", System.get_env("LOOM_DEV_CWD") || File.cwd!())

    port = opts[:port] || 7070

    children =
      Loom.Server.Dev.children(
        workflows: directory,
        port: port,
        skip_time: opts[:skip_time] || false
      )

    {:ok, _} = Supervisor.start_link(children, strategy: :one_for_all)
    workflows = Loom.Server.Dev.load!(directory) |> Map.keys() |> Enum.sort()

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
