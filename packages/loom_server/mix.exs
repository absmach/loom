# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomServer.MixProject do
  use Mix.Project

  def project do
    [app: :loom_server, version: "0.4.0", elixir: "~> 1.17", deps: deps()]
  end

  def application, do: [extra_applications: [:logger, :inets, :ssl, :public_key]]

  defp deps do
    [
      {:loom_elixir, path: Path.expand("../loom_elixir", __DIR__)},
      {:bandit, "~> 1.15"},
      {:jason, "~> 1.4"},
      {:opentelemetry, "~> 1.7.0", only: :test, runtime: false},
      # loom_trace needs the API in every environment; the SDK stays test-only.
      {:opentelemetry_api, "~> 1.5.0"},
      {:loom_client, path: Path.expand("../loom_client", __DIR__), only: :test}
    ]
  end
end
