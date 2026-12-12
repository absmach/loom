# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomElixir.MixProject do
  use Mix.Project

  def project do
    [
      app: :loom_elixir,
      version: "0.5.0",
      elixir: "~> 1.17",
      deps: [{:loom_core, path: Path.expand("../../apps/loom_core", __DIR__)}],
      description: "In-process Elixir SDK for Loom workflows",
      start_permanent: Mix.env() == :prod
    ]
  end

  # inets and ssl carry Loom.Alerts' HTTPS requests.
  def application, do: [extra_applications: [:logger, :inets, :ssl, :public_key]]
end
