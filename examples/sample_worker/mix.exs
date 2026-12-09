# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule SampleWorker.MixProject do
  use Mix.Project

  def project do
    [
      app: :sample_worker,
      version: "0.1.0",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: [
        {:loom_client, path: Path.expand("../../packages/loom_client", __DIR__)},
        {:authoring_worker, path: "../authoring_worker"}
      ],
      releases: [sample_worker: []]
    ]
  end

  def application, do: [mod: {SampleWorker.Application, []}, extra_applications: [:logger]]
end
