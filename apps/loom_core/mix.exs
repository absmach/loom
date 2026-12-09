# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomCore.MixProject do
  use Mix.Project

  def project do
    if String.to_integer(System.otp_release()) < 27 do
      Mix.raise("Loom requires Erlang/OTP 27 or newer for the native JSON contract")
    end

    [
      app: :loom_core,
      version: "0.4.0",
      compilers: [:erlang, :app],
      deps: [
        {:loom_store, path: Path.expand("../loom_store", __DIR__)},
        {:loom_trace, path: Path.expand("../loom_trace", __DIR__)}
      ]
    ]
  end

  def application do
    [mod: {:loom_core_app, []}, extra_applications: [:crypto]]
  end
end
