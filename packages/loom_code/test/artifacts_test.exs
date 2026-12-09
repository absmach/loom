# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.ArtifactsTest do
  use ExUnit.Case, async: true

  defmodule Fixture do
    def execute(%{input: %{"workflow" => %{"large" => true} = output}} = envelope, _),
      do:
        Loom.Operation.result(
          envelope,
          :completed,
          Map.put(output, "body", String.duplicate("x", 17_000))
        )

    def execute(envelope, _),
      do: Loom.Operation.result(envelope, :completed, envelope.input["workflow"])

    def authorize(:read, _, _, %{policy: table}) do
      count = :ets.update_counter(table, :reads, 1, {:reads, 0})

      case :ets.lookup(table, :deny_after) do
        [{:deny_after, limit}] when count > limit -> :deny
        _ -> :allow
      end
    end

    def authorize(_, _, _, _), do: :allow
  end

  setup do
    root = Path.join(System.tmp_dir!(), "loom-patch-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    git(root, ["init", "-b", "main"])
    git(root, ["config", "user.name", "Patch fixture"])
    git(root, ["config", "user.email", "fixture@localhost"])
    File.write!(Path.join(root, "value.txt"), "initial\n")
    File.write!(Path.join(root, "removed.txt"), "remove me\n")
    File.write!(Path.join(root, "binary.dat"), <<0, 1, 2, 3>>)
    git(root, ["add", "."])
    git(root, ["commit", "-m", "Base"])
    base = git(root, ["rev-parse", "HEAD"])
    File.write!(Path.join(root, "value.txt"), "candidate\n")
    File.chmod!(Path.join(root, "value.txt"), 0o755)
    File.rm!(Path.join(root, "removed.txt"))
    File.write!(Path.join(root, "binary.dat"), <<0, 4, 5, 6, 255>>)
    File.ln_s!("value.txt", Path.join(root, "link"))
    git(root, ["add", "-A"])
    tree = git(root, ["write-tree"])
    table = :ets.new(:patch_policy, [:public])

    instance =
      start_supervised!(
        {Loom,
         id: "patch-#{System.unique_integer([:positive])}",
         storage: Loom.Code.TestStorage.storage(),
         authorization: %{module: Fixture, options: %{policy: table}},
         operations: %{
           {"code.candidate", "2"} => %{module: Fixture, options: %{}, effect: :read_only},
           {"code.publish", "2"} => %{module: Fixture, options: %{}, effect: :read_only},
           {"draft", "1"} => %{module: Fixture, options: %{}, effect: :read_only}
         }}
      )

    context = %{
      schema_version: 1,
      scope: %{application: "patch-test", tenant: "t", resource: "r"},
      actor: %{id: "reader", authority_ref: "test"}
    }

    %{
      instance: instance,
      context: context,
      root: root,
      base: base,
      tree: tree,
      repositories: %{"r" => %{path: root}},
      policy: table
    }
  end

  test "complete text, binary, deletion, mode and symlink changes reproduce the recorded tree",
       f do
    target = record(f)
    {:ok, patch} = fetch(f, target)
    assert patch.byte_size == byte_size(patch.bytes)
    assert patch.sha256 == Base.encode16(:crypto.hash(:sha256, patch.bytes), case: :lower)
    assert patch.filename == "candidate-#{f.tree}.patch"
    assert patch.content_type == "text/plain; charset=utf-8"
    assert patch.bytes =~ "GIT binary patch"
    assert patch.bytes =~ "new mode 100755"
    assert patch.bytes =~ "deleted file mode"
    assert patch.bytes =~ "new file mode 120000"

    # Reading the export must neither change HEAD nor stage/replace worktree data.
    assert git(f.root, ["rev-parse", "HEAD"]) == f.base
    assert git(f.root, ["write-tree"]) == f.tree
    File.write!(Path.join(f.root, "value.txt"), "unreviewed worktree change\n")
    assert {:ok, ^patch} = fetch(f, target)

    destination = Path.join(f.root, "apply-fixture")
    git(f.root, ["clone", "--quiet", "--no-hardlinks", f.root, destination])
    patch_path = Path.join(f.root, "candidate.patch")
    File.write!(patch_path, patch.bytes)
    git(destination, ["apply", "--index", "--binary", patch_path])
    assert git(destination, ["write-tree"]) == f.tree
  end

  test "native evidence survives external object loss; restoring host bytes restores the same export",
       f do
    target = record(f)
    {:ok, original} = fetch(f, target)
    objects = Path.join(f.root, ".git/objects")
    backup = Path.join(f.root, "saved-objects")
    File.rename!(objects, backup)
    File.mkdir_p!(objects)
    assert {:error, :unavailable} = fetch(f, target)

    assert {:ok, %{output_available: true}} =
             Loom.attempt(
               f.instance,
               f.context,
               target.workflow_id,
               target.step_id,
               target.attempt_id
             )

    File.rm_rf!(objects)
    File.rename!(backup, objects)
    assert {:ok, ^original} = fetch(f, target)
  end

  test "exports published and empty candidates without inventing changes", f do
    target = record(f, %{"base" => f.base, "tree" => f.base}, {"code.publish", "2"})
    assert {:ok, %{bytes: "", byte_size: 0}} = fetch(f, target)
  end

  test "oversized patches are omitted and never returned as partial files", f do
    File.write!(Path.join(f.root, "large.txt"), String.duplicate("candidate line\n", 25_000))
    git(f.root, ["add", "large.txt"])
    target = record(f, %{"base" => f.base, "tree" => git(f.root, ["write-tree"])})
    assert {:error, :omitted} = fetch(f, target)
  end

  test "public output omission cannot be bypassed through the repository catalog", f do
    target = record(f, %{"base" => f.base, "tree" => f.tree, "large" => true})
    assert {:error, :omitted} = fetch(f, target)
    :ets.insert(f.policy, [{:reads, 0}, {:deny_after, 1}])
    assert {:error, :unavailable} = fetch(f, target)
  end

  test "Git replacement objects cannot retarget the exported tree", f do
    target = record(f)
    {:ok, patch} = fetch(f, target)
    original_tree = git(f.root, ["rev-parse", f.base <> "^{tree}"])
    git(f.root, ["replace", f.tree, original_tree])
    assert {:ok, ^patch} = fetch(f, target)
  end

  test "non UTF-8 text patches fail closed rather than exporting the process placeholder", f do
    File.write!(Path.join(f.root, "non-utf8.txt"), <<255, 254, 10>>)
    git(f.root, ["add", "non-utf8.txt"])
    target = record(f, %{"base" => f.base, "tree" => git(f.root, ["write-tree"])})
    assert {:error, :unavailable} = fetch(f, target)
  end

  test "missing objects, invalid identities, mismatched evaluations and missing catalogs fail closed",
       f do
    for output <- [
          %{"base" => f.base, "tree" => String.duplicate("a", 40)},
          %{"base" => "HEAD", "tree" => f.tree},
          %{"base" => f.base, "tree" => "--output=bad"},
          %{
            "base" => f.base,
            "tree" => f.tree,
            "validation" => %{"provenance" => %{"subject_digest" => f.base}}
          }
        ] do
      assert {:error, :unavailable} = fetch(f, record(f, output))
    end

    target = record(f)
    assert {:error, :unavailable} = fetch(%{f | repositories: %{}}, target)
    assert {:error, :unavailable} = fetch(f, %{target | attempt_id: "missing"})
    assert {:error, :unavailable} = fetch(f, record(f, %{}, {"draft", "1"}))
  end

  test "scope and read revocation apply on every download, including after extraction", f do
    target = record(f)
    {:ok, _} = fetch(f, target)
    other = put_in(f.context.scope.tenant, "other")
    assert {:error, :unavailable} = fetch(other, target)
    :ets.insert(f.policy, [{:reads, 0}, {:deny_after, 1}])
    assert {:error, :unavailable} = fetch(f, target)
    assert [{:reads, 2}] = :ets.lookup(f.policy, :reads)
    assert {:error, :unavailable} = fetch(f, target)
  end

  test "external diff and textconv helpers never run", f do
    marker = Path.join(f.root, "unexpected-helper")
    helper = Path.join(f.root, "helper")
    File.write!(helper, "#!/bin/sh\ntouch '#{marker}'\n")
    File.chmod!(helper, 0o700)
    File.write!(Path.join(f.root, ".gitattributes"), "value.txt diff=fixture\n")
    git(f.root, ["config", "diff.external", helper])
    git(f.root, ["config", "diff.fixture.textconv", helper])
    {:ok, patch} = fetch(f, record(f))
    assert patch.bytes =~ "+candidate"
    refute File.exists?(marker)
  end

  defp fetch(f, target),
    do: Loom.Code.Artifacts.patch(f.instance, f.context, target, f.repositories)

  defp record(f, output \\ nil, {operation, version} \\ {"code.candidate", "2"}) do
    definition =
      Loom.Workflow.new("Patch evidence",
        definition_version: "1",
        policy_version: "1",
        limits: %{Loom.Testing.fixture().limits | max_output_bytes: 32_768}
      )
      |> Loom.Workflow.operation("candidate", operation, version)

    key = "fixture-#{System.unique_integer([:positive])}"

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        f.instance,
        f.context,
        Loom.Workflow.submission(
          definition,
          key,
          key,
          output || %{"base" => f.base, "tree" => f.tree}
        )
      )

    {:ok, %{steps: [step]}} = Loom.Testing.await_status(f.instance, f.context, id, :completed)
    %{workflow_id: id, step_id: "candidate", attempt_id: hd(step.attempts).attempt_id}
  end

  defp git(root, args) do
    {output, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
    String.trim(output)
  end
end
