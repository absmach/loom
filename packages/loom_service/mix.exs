defmodule LoomService.MixProject do
  use Mix.Project

  def project do
    [
      app: :loom_service,
      version: "0.3.1",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: [{:loom_server, path: Path.expand("../loom_server", __DIR__)}],
      releases: [loom: [include_executables_for: [:unix]]]
    ]
  end

  def application,
    do: [mod: {LoomService.Application, []}, extra_applications: [:logger]]
end
