# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Mix.Tasks.Compile.LoomCodeGuard do
  use Mix.Task.Compiler

  def run(_) do
    {output, status} =
      System.cmd("sh", [Path.expand("scripts/build_runtime.sh", __DIR__)], stderr_to_stdout: true)

    if status != 0, do: Mix.raise("Loom Code process guard failed: #{output}")
    {:ok, []}
  end
end

defmodule LoomCode.MixProject do
  use Mix.Project

  def project do
    [
      app: :loom_code,
      version: "0.4.0",
      elixir: "~> 1.17",
      compilers: [:loom_code_guard] ++ (Mix.compilers() -- [:erlang]),
      deps: [{:loom_elixir, path: Path.expand("../loom_elixir", __DIR__)}],
      releases: [loom_code: []]
    ]
  end

  def application, do: [mod: {Loom.Code.Application, []}, extra_applications: [:crypto, :logger]]
end
