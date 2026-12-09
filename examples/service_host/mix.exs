# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule ServiceHost.MixProject do
  use Mix.Project

  def project do
    [
      app: :service_host,
      version: "0.1.0",
      elixir: "~> 1.17",
      deps: [
        {:loom_server, path: Path.expand("../../packages/loom_server", __DIR__)},
        {:opentelemetry, "~> 1.7.0", runtime: false}
      ],
      start_permanent: Mix.env() == :prod,
      releases: [service_host: [applications: [opentelemetry: :load]]]
    ]
  end

  def application, do: [mod: {ServiceHost.Application, []}, extra_applications: [:logger]]
end
