# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule RemoteHost.MixProject do
  use Mix.Project

  def project do
    [
      app: :remote_host,
      version: "0.1.0",
      elixir: "~> 1.17",
      deps: [{:loom_elixir, path: Path.expand("../../packages/loom_elixir", __DIR__)}]
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto]]
end
