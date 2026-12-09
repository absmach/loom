# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule AuthoringWorker.MixProject do
  use Mix.Project

  def project,
    do: [
      app: :authoring_worker,
      version: "0.1.0",
      elixir: "~> 1.17",
      elixirc_paths: ["lib", "priv"],
      deps: []
    ]

  def application, do: []
end
