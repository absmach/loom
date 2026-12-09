# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.ApprovalsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Loom.Dashboard.Approvals

  test "historical evidence is escaped and unmapped gates never link to another step" do
    event = %{
      sequence: 25,
      at_unix_ms: 1,
      data: %{
        "decision" => "approve",
        "gate_id" => "foreign",
        "actor_id" => "<script>actor</script>",
        "candidate_digest" => "<b>fingerprint</b>"
      }
    }

    run = %{workflow_id: "run", steps: [%{id: "accept", kind: :gate, gate_id: "local"}]}

    html =
      render_component(&Approvals.record/1, event: event, run: run, base: "/loom", params: %{})

    assert html =~ "&lt;script&gt;actor"
    refute html =~ "<script>"
    assert html =~ "&lt;b&gt;fingerprint"
    assert html =~ "Unknown"
    refute html =~ "View current gate"
    assert html =~ "Historical record"
    assert html =~ "event_after=24"
    assert Approvals.outcome(%{data: %{"decision" => "unexpected"}}) == "Unknown"
    assert Approvals.step(%{steps: [%{id: "legacy", kind: :gate}]}, %{data: %{}}) == nil
  end

  test "candidate navigation pins the latest completed dependency attempt without substituting older attempts" do
    run = %{
      steps: [
        %{
          id: "review",
          kind: :operation,
          attempts: [
            %{attempt_id: "first", status: :failed},
            %{attempt_id: "second", status: :completed}
          ]
        },
        %{
          id: "retrying",
          kind: :operation,
          attempts: [
            %{attempt_id: "old", status: :completed},
            %{attempt_id: "new", status: :running}
          ]
        },
        %{id: "gate", kind: :gate},
        %{id: "empty", kind: :operation, attempts: []}
      ]
    }

    assert Approvals.evidence_links(run, %{
             dependencies: ["review", "retrying", "gate", "empty", "missing"]
           }) == [%{step: "review", attempt: "second"}]
  end

  test "decision target names policy and direct consequences without claiming execution" do
    step = %{
      id: "accept",
      dependencies: ["review"],
      gate: %{policy: "<b>Editorial</b>", policy_version: "2"}
    }

    run = %{
      steps: [
        step,
        %{id: "publish", dependencies: ["accept"]},
        %{id: "unrelated", dependencies: []}
      ]
    }

    html = render_component(&Approvals.target/1, run: run, step: step)
    assert html =~ "Decision for accept"
    assert html =~ "&lt;b&gt;Editorial&lt;/b&gt;"
    assert html =~ "version 2"
    assert html =~ "publish"
    refute html =~ "unrelated"
    assert html =~ "may then become eligible"
    assert html =~ "Rejects this workflow"
    assert html =~ "already dispatched"
  end
end
