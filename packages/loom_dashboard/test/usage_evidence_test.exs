# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.UsageEvidenceTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Loom.Dashboard.UsageEvidence

  test "changed snapshots show no stale entries and offer a context-preserving restart" do
    html =
      render_component(&UsageEvidence.contributors/1,
        page: %{status: :snapshot_changed},
        base: "/loom",
        params: %{
          "workspace" => "review",
          "view" => "usage",
          "q" => "invoice",
          "usage_cursor" => "old"
        }
      )

    assert html =~ "readable cohort changed"
    assert html =~ "First page"
    assert html =~ "workspace=review"
    assert html =~ "q=invoice"
    refute html =~ "usage_cursor=old"
    refute html =~ "<tbody>"
  end

  test "contributors expose exact attempt links and distinguish missing charges from zero" do
    row = %{
      workflow_id: "run",
      step_id: "<step>",
      attempt_id: "a-1",
      number: 2,
      status: :completed,
      budget: %{
        status: :reserved,
        usage_microunits: :null,
        reserved_microunits: 15,
        correction_count: 0
      }
    }

    page = %{status: :available, entries: [row], offset: 0, has_more: true, next_cursor: "next"}

    html =
      render_component(&UsageEvidence.contributors/1,
        page: page,
        base: "/loom",
        params: %{"workspace" => "review", "view" => "usage", "q" => "invoice"}
      )

    assert html =~ "attempt=a-1"
    assert html =~ "tab=usage"
    assert html =~ "list_q=invoice"
    assert html =~ "list_workspace=review"
    assert html =~ "Unknown"
    assert html =~ "&lt;step&gt;"
    assert html =~ "usage_cursor=next"
    refute html =~ "<step>"
  end

  test "durable correction history escapes labels and preserves original zero and receipt identity" do
    history = %{
      status: :settled,
      original_usage_microunits: 0,
      effective_usage_microunits: 8,
      original_receipt_fingerprint: String.duplicate("a", 64),
      corrections: [
        %{
          number: 1,
          previous_usage_microunits: 0,
          usage_microunits: 8,
          actor_id: "<script>actor</script>",
          command_id: "command",
          corrected_at_unix_ms: 1,
          receipt_fingerprint: String.duplicate("b", 64)
        }
      ]
    }

    html =
      render_component(&UsageEvidence.history/1,
        evidence: %{attempt_id: "a", usage_history: history}
      )

    assert html =~ "0 → 8 microunits"
    assert html =~ "Original verified charge"
    assert html =~ String.duplicate("b", 64)
    assert html =~ "&lt;script&gt;actor"
    refute html =~ "<script>"
    assert html =~ "not receipt bodies"
  end
end
