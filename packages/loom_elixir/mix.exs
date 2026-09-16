defmodule LoomElixir.MixProject do
  use Mix.Project

  def project do
    [
      app: :loom_elixir,
      version: "0.1.0",
      elixir: "~> 1.17",
      deps: [{:loom_core, path: Path.expand("../../apps/loom_core", __DIR__)}],
      description: "In-process Elixir SDK for Loom workflows",
      start_permanent: Mix.env() == :prod
    ]
  end

  def application, do: [extra_applications: [:logger]]
end
