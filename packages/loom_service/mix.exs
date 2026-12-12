# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomService.MixProject do
  use Mix.Project

  def project do
    [
      app: :loom_service,
      version: "0.5.0",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: [
        {:loom_server, path: Path.expand("../loom_server", __DIR__)},
        {:loom_dashboard, path: Path.expand("../loom_dashboard", __DIR__)},
        {:lazy_html, "~> 0.1", only: :test}
      ],
      # Starting this application starts the server, from the environment.
      aliases: [test: "test --no-start"],
      releases: [loom: [include_executables_for: [:unix]]]
    ]
  end

  def application,
    do: [mod: {LoomService.Application, []}, extra_applications: [:logger]]
end
