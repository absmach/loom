# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomStore.MixProject do
  use Mix.Project

  def project do
    [
      app: :loom_store,
      version: "0.4.0",
      compilers: [:erlang, :app],
      deps: [{:epgsql, "== 4.8.0"}, {:pooler, "== 1.7.0"}]
    ]
  end

  def application do
    [
      mod: {:loom_store_app, []},
      extra_applications: [:crypto, :ssl, :epgsql, :pooler],
      env: [backend: :loom_store_ets]
    ]
  end
end
