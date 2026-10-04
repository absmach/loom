defmodule LoomClient.MixProject do
  use Mix.Project

  def project do
    [app: :loom_client, version: "0.1.0", elixir: "~> 1.17", deps: [{:jason, "~> 1.4"}]]
  end

  def application, do: [extra_applications: [:logger, :crypto, :inets, :ssl]]
end
