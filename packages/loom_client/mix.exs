# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomClient.MixProject do
  use Mix.Project

  def project do
    [
      app: :loom_client,
      version: "0.5.0",
      elixir: "~> 1.17",
      deps: [
        {:jason, "~> 1.4"},
        {:loom_trace, path: Path.expand("../../apps/loom_trace", __DIR__)}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto, :inets, :ssl]]
end
