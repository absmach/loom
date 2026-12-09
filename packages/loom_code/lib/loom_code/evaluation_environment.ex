# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.EvaluationEnvironment do
  @moduledoc false

  @lockfiles ~w(mix.lock package-lock.json pnpm-lock.yaml yarn.lock uv.lock poetry.lock Cargo.lock Gemfile.lock composer.lock go.sum)
  def lockfiles, do: @lockfiles

  # Capture a bounded inventory at execution time, never during inspection.
  # These observations do not establish a complete or immutable environment.
  def capture(worktree, config) do
    runtime = [
      entry("runtime", "Erlang/OTP", System.otp_release()),
      entry("runtime", "Elixir", System.version()),
      entry("dependency", "Loom Code", Application.spec(:loom_code, :vsn) |> to_string())
    ]

    Enum.filter(runtime ++ git(worktree, config), fn item ->
      value = item["version"]
      is_binary(value) and String.valid?(value) and byte_size(value) in 1..160
    end)
  end

  defp git(worktree, config) do
    command =
      Loom.Code.Repository.runtime(worktree, config)
      |> Map.put(:timeout_ms, min(config.timeout_ms, 1000))
      |> Map.put(:max_output_bytes, 256)

    case Loom.Code.Process.run("git", ["--version"], command) do
      {:ok, %{output: "git version " <> version}} ->
        [entry("tool", "Git", String.trim(version))]

      _ ->
        []
    end
  rescue
    _ -> []
  end

  # Read object identities from the already recorded candidate tree. No file
  # contents, working-tree symlink targets, filters or dependency tools are read.
  def candidate(environment, worktree, tree, repository, config) do
    locks =
      candidate_locks(worktree, tree, Map.get(repository, :evaluation_lockfiles, []), config)

    image =
      case Map.get(repository, :evaluation_image_digest) do
        nil ->
          []

        digest ->
          [
            %{
              "kind" => "image",
              "name" => "Execution image (configured)",
              "version" => digest,
              "source" => "declared"
            }
          ]
      end

    Enum.reduce(environment ++ locks ++ image, [], fn item, entries ->
      next = entries ++ [item]

      if length(next) <= 8 and IO.iodata_length(:json.encode(next)) <= 2048,
        do: next,
        else: entries
    end)
  end

  defp candidate_locks(_, _, [], _), do: []

  defp candidate_locks(worktree, tree, names, config) do
    if is_binary(tree) and Regex.match?(~r/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/, tree) do
      command =
        Loom.Code.Repository.runtime(worktree, config)
        |> Map.put(:timeout_ms, min(config.timeout_ms, 1000))
        |> Map.put(:max_output_bytes, 2048)

      case Loom.Code.Process.run(
             "git",
             ["--no-replace-objects", "ls-tree", "-z", tree, "--" | names],
             command
           ) do
        {:ok, %{output: output}} ->
          output
          |> String.split(<<0>>, trim: true)
          |> Enum.flat_map(fn line ->
            case Regex.run(
                   ~r/\A100(?:644|755) blob ([a-f0-9]{40}|[a-f0-9]{64})\t([^\t\n]+)\z/,
                   line
                 ) do
              [_, digest, name] when name in @lockfiles ->
                if name in names do
                  algorithm = if byte_size(digest) == 40, do: "git-sha1:", else: "git-sha256:"
                  [entry("dependency", "Candidate lockfile: " <> name, algorithm <> digest)]
                else
                  []
                end

              _ ->
                []
            end
          end)

        _ ->
          []
      end
    else
      []
    end
  rescue
    _ -> []
  end

  defp entry(kind, name, version),
    do: %{"kind" => kind, "name" => name, "version" => version, "source" => "observed"}
end
