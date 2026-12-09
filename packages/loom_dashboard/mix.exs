# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomDashboard.MixProject do
  use Mix.Project

  def project do
    [app: :loom_dashboard, version: "0.4.0", elixir: "~> 1.17", deps: deps()]
  end

  def application, do: [extra_applications: [:logger]]

  defp deps do
    [
      {:loom_client, path: Path.expand("../loom_client", __DIR__)},
      {:loom_elixir, path: Path.expand("../loom_elixir", __DIR__)},
      {:phoenix, "~> 1.8.0"},
      {:phoenix_live_view, "~> 1.2.0"},
      {:phoenix_html, "~> 4.3"},
      {:jason, "~> 1.4"},
      {:lazy_html, "~> 0.1", only: :test}
    ]
  end
end
