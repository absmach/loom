# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dev.DeploymentTest do
  use ExUnit.Case, async: false
  alias Loom.Dev.Deployment, as: D

  setup do
    root = Path.join(System.tmp_dir!(), "loom-promote-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    source =
      Path.join(:code.priv_dir(:loom_authoring), "templates/document/workflow.json")
      |> File.read!()

    {:ok, artifact} = D.artifact(source, Loom.Dev.contracts())
    artifact = json(artifact)

    policy = %{
      "schema_version" => 1,
      "target" => "owned-development",
      "registry_directory" => root,
      "approved" => [
        %{
          "artifact_digest" => D.digest(artifact),
          "receipt_ref" => "reviewed-artifact",
          "expires_at_unix_ms" => System.system_time(:millisecond) + 60_000
        }
      ]
    }

    %{
      artifact: artifact,
      policy: policy,
      capabilities: json(Loom.Authoring.capabilities()),
      root: root
    }
  end

  defp json(value), do: value |> Jason.encode!() |> Jason.decode!()

  test "promotion needs current review, unchanged requirements and compatible host", c do
    assert {:error, _} =
             D.promote(
               c.artifact,
               %{c.policy | "approved" => []},
               c.capabilities,
               Loom.Dev.contracts()
             )

    expired = put_in(c.policy, ["approved", Access.at(0), "expires_at_unix_ms"], 0)
    assert {:error, _} = D.promote(c.artifact, expired, c.capabilities, Loom.Dev.contracts())

    assert {:error, _} =
             D.promote(c.artifact, c.policy, %{"profile" => "fixed-v1"}, Loom.Dev.contracts())

    changed = Enum.map(Loom.Dev.contracts(), &Map.put(&1, "effect", "billable"))
    assert {:error, _} = D.promote(c.artifact, c.policy, c.capabilities, changed)
    tampered = put_in(c.artifact, ["definition", "definition_version"], "2")
    assert {:error, _} = D.promote(tampered, c.policy, c.capabilities, Loom.Dev.contracts())
    refute File.exists?(c.root)
    assert {:ok, first} = D.promote(c.artifact, c.policy, c.capabilities, Loom.Dev.contracts())
    assert first.state == "staged"
    assert {:ok, ^first} = D.promote(c.artifact, c.policy, c.capabilities, Loom.Dev.contracts())
  end

  test "old waiting run retains definition and evidence when a reviewed new version is staged",
       c do
    {:ok, old} = Loom.Authoring.decode(c.artifact["definition"])

    old = %{
      old
      | steps: [Enum.find(old.steps, &(&1.kind == :gate)) |> Map.put(:dependencies, [])]
    }

    context = %{
      schema_version: 1,
      scope: %{application: "test", tenant: "test", resource: "versions"},
      actor: %{id: "author", authority_ref: "fixture"}
    }

    {:ok, instance} =
      Loom.start_link(
        id: "versions-#{System.unique_integer([:positive])}",
        storage: :ets,
        authorization: %{module: Loom.Dev.Fixtures.Policy, options: %{}},
        operations: %{}
      )

    try do
      {:ok, before_artifact} = D.artifact(json(old), [])
      before_artifact = json(before_artifact)
      review = hd(c.policy["approved"])

      policy = %{
        c.policy
        | "approved" => [%{review | "artifact_digest" => D.digest(before_artifact)}]
      }

      assert {:ok, _} = D.promote(before_artifact, policy, c.capabilities, [])
      command = Loom.Workflow.submission(old, "old-submit", "old", %{})
      {:ok, submitted} = Loom.submit(instance, context, command)

      {:ok, before} =
        Loom.Testing.await_status(instance, context, submitted.workflow_id, :waiting_for_approval)

      new = %{old | definition_version: "2"}
      {:ok, new_artifact} = D.artifact(json(new), [])
      new_artifact = json(new_artifact)
      policy = %{policy | "approved" => [%{review | "artifact_digest" => D.digest(new_artifact)}]}
      assert {:ok, _} = D.promote(new_artifact, policy, c.capabilities, [])

      {:ok, next} =
        Loom.submit(instance, context, Loom.Workflow.submission(new, "new-submit", "new", %{}))

      assert {:ok, _} =
               Loom.Testing.await_status(
                 instance,
                 context,
                 next.workflow_id,
                 :waiting_for_approval
               )

      assert {:ok, after_promotion} = Loom.get(instance, context, submitted.workflow_id)
      assert Map.delete(after_promotion, :duration_ms) == Map.delete(before, :duration_ms)
      assert {:ok, ^submitted} = Loom.submit(instance, context, command)
      assert length(Path.wildcard(Path.join(c.root, "*.json"))) == 2

      {:ok, decision} =
        Loom.Workflow.decision(before, "approve", "old-approval", :approve, "fixture-reviewed")

      assert {:ok, receipt} = Loom.decide_gate(instance, context, decision)
      assert {:ok, ^receipt} = Loom.decide_gate(instance, context, decision)

      assert {:ok, _} =
               Loom.Testing.await_status(instance, context, submitted.workflow_id, :completed)
    after
      Supervisor.stop(instance)
    end
  end
end
