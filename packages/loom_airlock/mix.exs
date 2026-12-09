# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomAirlock.MixProject do
  use Mix.Project

  def project do
    [
      app: :loom_airlock,
      version: "0.4.0",
      elixir: "~> 1.17",
      deps: [
        {:loom_client, path: Path.expand("../loom_client", __DIR__)},
        {:airlock,
         path: System.get_env("LOOM_AIRLOCK_PATH") || Path.expand("../../../airlock", __DIR__)},
        {:loom_server, path: Path.expand("../loom_server", __DIR__), only: :test},
        {:k8s, "~> 2.8"},
        {:jason, "~> 1.4"}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto]]
end
