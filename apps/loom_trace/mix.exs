defmodule LoomTrace.MixProject do
  use Mix.Project

  def project,
    do: [
      app: :loom_trace,
      version: "0.2.0",
      compilers: [:erlang, :app],
      deps: [{:opentelemetry_api, "~> 1.5.0"}]
    ]

  def application, do: []
end
