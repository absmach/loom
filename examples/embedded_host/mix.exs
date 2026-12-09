# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule EmbeddedHost.MixProject do
  use Mix.Project

  def project do
    [
      app: :embedded_host,
      version: "0.1.0",
      elixir: "~> 1.17",
      deps: [{:loom_elixir, path: Path.expand("../../packages/loom_elixir", __DIR__)}],
      start_permanent: Mix.env() == :prod,
      releases: [embedded_host: []]
    ]
  end

  def application do
    [mod: {EmbeddedHost.Application, []}, extra_applications: [:logger]]
  end
end
