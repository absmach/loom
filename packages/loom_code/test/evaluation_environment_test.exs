# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.EvaluationEnvironmentTest do
  use ExUnit.Case, async: true

  alias Loom.Code.{Config, EvaluationEnvironment, Repository}

  test "host configuration accepts bounded lockfile selections and digest-only image declarations" do
    repository = %{path: "/tmp/fixture", checks: [{"true", []}]}

    config = fn repo ->
      Config.new!(%{
        repositories: %{"fixture" => repo},
        workspace_root: "/tmp/fixture-worktrees",
        agent: %{module: Loom.Code.CLIAgent, options: %{provider: :codex}}
      })
    end

    assert config.(repository).repositories["fixture"].evaluation_lockfiles == []
    refute config.(repository).repositories["fixture"].evaluation_image_digest

    configured =
      Map.merge(repository, %{
        evaluation_lockfiles: ["mix.lock", "uv.lock", "go.sum"],
        evaluation_image_digest: "sha256:" <> String.duplicate("a", 64)
      })

    assert config.(configured).repositories["fixture"].evaluation_lockfiles == [
             "mix.lock",
             "uv.lock",
             "go.sum"
           ]

    for names <- [
          nil,
          "mix.lock",
          ["../mix.lock"],
          ["/tmp/mix.lock"],
          ["mix.lock", "mix.lock"],
          ["mix.lock", "uv.lock", "go.sum", "yarn.lock"],
          ["private.txt"]
        ] do
      assert_raise MatchError, fn ->
        config.(Map.put(repository, :evaluation_lockfiles, names))
      end
    end

    for image <- [
          "latest",
          "repo/image:tag",
          "sha256:bad",
          "sha256:" <> String.duplicate("A", 64),
          1
        ] do
      assert_raise MatchError, fn ->
        config.(Map.put(repository, :evaluation_image_digest, image))
      end
    end
  end

  for format <- ["sha1", "sha256"] do
    @format format
    test "#{format} candidate identities use immutable blobs and omit links, missing files and contents" do
      root = Path.join(System.tmp_dir!(), "loom-lockfiles-#{System.system_time(:nanosecond)}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)
      config = %{timeout_ms: 2000, max_output_bytes: 8192}
      Repository.git!(root, ["init", "--object-format=" <> @format], config)
      File.write!(Path.join(root, "mix.lock"), "PRIVATE lockfile contents")
      File.ln_s!("/outside/private-file", Path.join(root, "package-lock.json"))
      tree = Repository.tree!(root, config)
      digest = Repository.git!(root, ["rev-parse", tree <> ":mix.lock"], config)

      repository = %{
        evaluation_lockfiles: ["mix.lock", "package-lock.json", "uv.lock"],
        evaluation_image_digest: "sha256:" <> String.duplicate("b", 64)
      }

      entries = EvaluationEnvironment.candidate([], root, tree, repository, config)

      assert entries == [
               %{
                 "kind" => "dependency",
                 "name" => "Candidate lockfile: mix.lock",
                 "version" => "git-" <> @format <> ":" <> digest,
                 "source" => "observed"
               },
               %{
                 "kind" => "image",
                 "name" => "Execution image (configured)",
                 "version" => repository.evaluation_image_digest,
                 "source" => "declared"
               }
             ]

      refute inspect(entries) =~ "PRIVATE"
      refute inspect(entries) =~ "outside"

      File.write!(Path.join(root, "mix.lock"), "different candidate dependencies")
      changed_tree = Repository.tree!(root, config)
      changed = EvaluationEnvironment.candidate([], root, changed_tree, repository, config)
      refute hd(changed)["version"] == hd(entries)["version"]
      assert EvaluationEnvironment.candidate([], root, tree, repository, config) == entries
      Repository.git!(root, ["replace", tree, changed_tree], config)
      assert EvaluationEnvironment.candidate([], root, tree, repository, config) == entries

      assert EvaluationEnvironment.candidate([], root, "--bad", repository, config) ==
               Enum.take(entries, -1)

      assert EvaluationEnvironment.candidate([], root, tree, %{}, config) == []

      filled =
        Enum.map(1..8, fn n ->
          %{
            "kind" => "dependency",
            "name" => to_string(n),
            "version" => "1",
            "source" => "observed"
          }
        end)

      assert EvaluationEnvironment.candidate(filled, root, tree, repository, config) == filled

      escaped =
        Enum.map(1..3, fn n ->
          %{
            "kind" => "dependency",
            "name" => to_string(n),
            "version" => String.duplicate(<<1>>, 160),
            "source" => "observed"
          }
        end)

      bounded = EvaluationEnvironment.candidate(escaped, root, tree, repository, config)
      assert IO.iodata_length(:json.encode(bounded)) <= 2048
    end
  end

  test "unavailable tool observation leaves it unknown while retaining runtime evidence" do
    missing =
      Path.join(System.tmp_dir!(), "missing-environment-#{System.unique_integer([:positive])}")

    entries =
      Loom.Code.EvaluationEnvironment.capture(missing, %{timeout_ms: 100, max_output_bytes: 1024})

    assert Enum.any?(entries, &(&1["name"] == "Elixir" and &1["version"] == System.version()))
    assert Enum.any?(entries, &(&1["name"] == "Loom Code"))
    refute Enum.any?(entries, &(&1["name"] == "Git"))
    assert Enum.all?(entries, &(&1["source"] == "observed"))

    assert EvaluationEnvironment.candidate(
             entries,
             missing,
             String.duplicate("a", 40),
             %{evaluation_lockfiles: ["mix.lock"]},
             %{timeout_ms: 100, max_output_bytes: 1024}
           ) == entries
  end
end
