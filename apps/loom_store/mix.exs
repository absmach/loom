defmodule LoomStore.MixProject do
  use Mix.Project

  def project do
    [
      app: :loom_store,
      version: "0.1.0",
      compilers: [:erlang, :app],
      deps: [{:epgsql, "== 4.8.0"}, {:pooler, "== 1.7.0"}]
    ]
  end

  def application do
    [
      mod: {:loom_store_app, []},
      extra_applications: [:crypto, :ssl, :epgsql, :pooler],
      included_applications: [:mnesia],
      env: [backend: :loom_store_ets]
    ]
  end
end
