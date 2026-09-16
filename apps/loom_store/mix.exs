defmodule LoomStore.MixProject do
  use Mix.Project

  def project do
    [app: :loom_store, version: "0.1.0", compilers: [:erlang, :app], deps: []]
  end

  def application do
    [
      mod: {:loom_store_app, []},
      included_applications: [:mnesia],
      env: [backend: :loom_store_ets]
    ]
  end
end
