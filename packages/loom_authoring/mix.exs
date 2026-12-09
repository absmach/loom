# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomAuthoring.MixProject do
  use Mix.Project

  def project do
    [
      app: :loom_authoring,
      version: "0.4.0",
      elixir: "~> 1.17",
      deps: [
        {:loom_elixir, path: "../loom_elixir"},
        {:loom_client, path: "../loom_client"},
        {:authoring_worker, path: "../../examples/authoring_worker"}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger]]
end
