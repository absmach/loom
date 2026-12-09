# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.DevTest do
  use ExUnit.Case, async: false

  setup do
    root = Path.join(System.tmp_dir!(), "loom-dev-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, root: root}
  end

  test "published schema is generated from the native descriptor" do
    schema =
      Path.join(:code.priv_dir(:loom_authoring), "definition.schema.json")
      |> File.read!()
      |> Jason.decode!()

    assert schema == Loom.Authoring.schema()
  end

  test "fresh consumer scaffolds test coding and parallel gated publication with exact replay", %{
    root: root
  } do
    for profile <- ["coding", "document", "agentic"] do
      dir = Path.join(root, profile)
      assert {:ok, _} = Loom.Dev.execute(["scaffold", profile, dir])
      file = Path.join(dir, "workflow.json")
      assert {:ok, %{valid: true}} = Loom.Dev.execute(["validate", file])

      assert {:ok, %{valid: true, submission_replay: true} = report} =
               Loom.Dev.execute(["test", file])

      if profile in ["document", "agentic"], do: assert(report.approval_replay)
      assert {:error, _} = Loom.Dev.execute(["scaffold", profile, dir])
    end
  end

  test "compile errors and incomplete inspection identities remain structured", %{root: root} do
    {:ok, _} = Loom.Dev.execute(["scaffold", "coding", root])
    File.write!(Path.join(root, "operation.ex"), "defmodule Broken do\n")

    assert {:error, %{error: %{code: "operation_compile_failed"}}} =
             Loom.Dev.execute(["test", Path.join(root, "workflow.json")])

    assert {:error, %{error: %{code: "incomplete_attempt_identity"}}} =
             Loom.Dev.execute(["inspect", "any", "--step", "generate"])
  end

  test "fixture JSON null matches the independent worker wire representation", %{root: root} do
    {:ok, _} = Loom.Dev.execute(["scaffold", "coding", root])
    File.write!(Path.join(root, "input.json"), ~s({"unused":null}))
    assert {:ok, %{valid: true}} = Loom.Dev.execute(["test", Path.join(root, "workflow.json")])
    assert Loom.Dev.Fixtures.wire(%{"nested" => [:null]}) == %{"nested" => [nil]}
    assert Loom.Dev.Fixtures.native(%{"nested" => [nil]}) == %{"nested" => [:null]}
  end

  test "validation repair and immutable registration", %{root: root} do
    dir = Path.join(root, "coding")
    {:ok, _} = Loom.Dev.execute(["scaffold", "coding", dir])
    file = Path.join(dir, "workflow.json")
    original = File.read!(file)

    bad =
      original |> Jason.decode!() |> put_in(["steps", Access.at(1), "dependencies"], ["missing"])

    File.write!(file, Jason.encode!(bad))

    assert {:ok, %{valid: false, diagnostics: [%{code: "unknown_dependency"}]}} =
             Loom.Dev.execute(["validate", file])

    File.write!(file, original)
    registry = Path.join(root, "registry")
    assert {:ok, first} = Loom.Dev.execute(["register", file, registry])
    assert {:ok, ^first} = Loom.Dev.execute(["register", file, registry])

    modified =
      original |> Jason.decode!() |> put_in(["steps", Access.at(0), "input", "source"], "changed")

    File.write!(file, Jason.encode!(modified))
    assert {:error, _} = Loom.Dev.execute(["register", file, registry])
    File.write!(file, Jason.encode!(Map.put(modified, "definition_version", "2")))
    assert {:ok, _} = Loom.Dev.execute(["register", file, registry])
    assert length(Path.wildcard(Path.join(registry, "*.json"))) == 2
    assert {:ok, %{valid: false}} = Loom.Dev.execute(["test", file])
  end
end
