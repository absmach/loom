defmodule DashboardHost.MixProject do
  use Mix.Project

  def project do
    [
      app: :dashboard_host,
      version: "0.1.0",
      elixir: "~> 1.17",
      deps: [
        {:loom_dashboard, path: Path.expand("../../packages/loom_dashboard", __DIR__)},
        {:bandit, "~> 1.12"},
        {:lazy_html, "~> 0.1", only: :test}
      ],
      start_permanent: Mix.env() == :prod,
      releases: [dashboard_host: [applications: [mnesia: :load]]]
    ]
  end

  def application, do: [mod: {DashboardHost.Application, []}, extra_applications: [:logger]]
end
