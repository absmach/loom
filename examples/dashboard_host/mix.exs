# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.MixProject do
  use Mix.Project

  def project do
    [
      app: :dashboard_host,
      version: "0.1.0",
      elixir: "~> 1.17",
      deps: [
        {:authoring_worker, path: "../authoring_worker"},
        {:loom_dashboard, path: Path.expand("../../packages/loom_dashboard", __DIR__)},
        {:loom_server, path: Path.expand("../../packages/loom_server", __DIR__)},
        {:bandit, "~> 1.15"},
        {:lazy_html, "~> 0.1", only: :test}
      ],
      start_permanent: Mix.env() == :prod,
      releases: [dashboard_host: []]
    ]
  end

  def application, do: [mod: {DashboardHost.Application, []}, extra_applications: [:logger]]
end
