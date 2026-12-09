# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.EvidenceTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Loom.Dashboard.Components

  test "unknown usage is distinct from a verified zero charge" do
    budget = %{
      status: :reserved,
      reason: :admitted,
      reserved_microunits: 60,
      usage_microunits: :null,
      limit_at_admission: 100,
      workflow_limit: 100
    }

    unknown = render_component(&Components.operation_budget/1, budget: budget)
    assert unknown =~ "Unknown"
    refute unknown =~ "0 microunits"

    zero =
      render_component(&Components.operation_budget/1,
        budget: %{budget | status: :settled, usage_microunits: 0}
      )

    assert zero =~ "0 microunits"
    refute zero =~ "Unknown"
  end

  test "capacity denial explains that work was not dispatched without offering a retry" do
    html =
      render_component(&Components.operation_capacity/1,
        capacity: %{status: :denied, reason: :outstanding_limit_reached, limit_at_admission: 2}
      )

    assert html =~ "outstanding operation limit was reached"
    assert html =~ "was not dispatched"
    assert html =~ "<strong>2</strong>"
    refute html =~ "<button"
    refute html =~ "reservation was released"
  end

  test "log search is literal, case insensitive and preserves excerpt line numbers" do
    evidence = %{
      log_excerpt:
        "INFO starting\nwarning [tool] unavailable\n<script>alert(1)</script>\nINFO done"
    }

    assert Components.log_lines(evidence, "INFO") == [{"INFO starting", 1}, {"INFO done", 4}]
    assert Components.log_lines(evidence, "[tool]") == [{"warning [tool] unavailable", 2}]
    assert Components.log_lines(evidence, "absent") == []
    assert Components.log_lines(%{log_excerpt: :null}, "") == []
  end

  test "activity makes pause, retention and capture limits visible and escapes metadata" do
    activity = %{
      paused: true,
      cursor: 1024,
      gap: true,
      page: %{
        workflow_id: "workflow-1",
        attempt_id: "attempt-1",
        gap: true,
        capture_enabled: true,
        last_sequence: 1025,
        retained_limit: 64,
        capture_limit: 1024,
        capture_limit_reached: true,
        cursor_ahead: false
      },
      entries: [
        %{
          sequence: 1024,
          at_unix_ms: 1,
          level: :warning,
          text: "<script>bad</script>",
          redaction: :applied,
          metadata: %{"tool" => "<img src=x>"}
        }
      ]
    }

    html = render_component(&Components.live_activity/1, activity: activity, params: %{})
    assert html =~ "Resume following"
    assert html =~ "New activity is available"
    assert html =~ "no longer retained"
    assert html =~ "Capture stopped"
    assert html =~ "Host redaction applied"
    refute html =~ "<script>"
    refute html =~ "<img src=x>"

    html =
      render_component(&Components.live_activity/1,
        activity: activity,
        params: %{"activity_level" => "info"}
      )

    assert html =~ "No matching records in this window"
  end

  test "captured null values differ from missing and omitted evidence and are escaped" do
    html =
      render_component(&Components.evidence_value/1,
        evidence: %{output: :null, output_available: true},
        field: :output
      )

    assert html =~ "null"
    refute html =~ "No output captured"

    html =
      render_component(&Components.evidence_value/1,
        evidence: %{output: :null, output_available: false},
        field: :output
      )

    assert html =~ "No output captured"

    html =
      render_component(&Components.evidence_value/1,
        evidence: %{
          output: :null,
          output_available: true,
          output_omitted: true,
          output_digest: "digest"
        },
        field: :output
      )

    assert html =~ "16 KiB inline limit"
    assert html =~ "Digest: digest"

    html =
      render_component(&Components.evidence_value/1,
        evidence: %{output: "<script>bad</script>", output_available: true},
        field: :output
      )

    refute html =~ "<script>"
    assert html =~ "&lt;script&gt;"
  end

  test "log rendering exposes truncation, escapes text and scopes empty search results" do
    evidence = %{
      attempt_id: "attempt-1",
      number: 1,
      status: :failed,
      duration_ms: :null,
      operation: "fixture",
      operation_version: "1",
      effect: :read_only,
      queued_at_unix_ms: :null,
      started_at_unix_ms: :null,
      finished_at_unix_ms: :null,
      input: :null,
      input_available: false,
      output_available: true,
      output: %{"reason" => "<script>failure</script>"},
      log_excerpt: "INFO start\n<script>log</script>",
      log_captured_bytes: 20000,
      log_excerpt_bytes: 32,
      log_truncated: true,
      log_text_available: true
    }

    assigns = [
      evidence: evidence,
      step: %{id: "step", attempts: [evidence]},
      run: %{workflow_id: "run"},
      base: "/loom",
      params: %{"log_q" => ""}
    ]

    html = render_component(&Components.attempt_logs/1, assigns)
    assert html =~ "Showing only the end"
    assert html =~ "redaction status is unknown"
    refute html =~ "<script>"
    assert html =~ "&lt;script&gt;log&lt;/script&gt;"
    execution = render_component(&Components.execution_evidence/1, assigns)
    assert execution =~ "&lt;script&gt;failure&lt;/script&gt;"

    # A call with its own retry policy shows its failed tries, last error and next run.
    call = %{
      key: "send",
      effect: :read_only,
      status: :open,
      attempt_id: "attempt-1",
      reused_count: 0,
      began_at_unix_ms: 0,
      finished_at_unix_ms: :null,
      tries: 2,
      last_error: %{"type" => "Timeout", "message" => "<b>provider down</b>"},
      retry_at_unix_ms: 1_000
    }

    execution =
      render_component(&Components.execution_evidence/1, Keyword.put(assigns, :journal, [call]))

    assert execution =~
             "failed 2× (last: Timeout: &lt;b&gt;provider down&lt;/b&gt;); runs again at"

    html =
      render_component(
        &Components.attempt_logs/1,
        Keyword.put(assigns, :params, %{"log_q" => "absent"})
      )

    assert html =~ "No matching lines in this excerpt"
    refute html =~ "&lt;script&gt;log&lt;/script&gt;"
  end

  test "corrected charges distinguish effective usage from the original verified zero" do
    budget = %{
      status: :settled,
      reason: :admitted,
      reserved_microunits: 60,
      usage_microunits: 25,
      original_usage_microunits: 0,
      correction_count: 2,
      limit_at_admission: 100,
      workflow_limit: 100
    }

    html = render_component(&Components.operation_budget/1, budget: budget)
    assert html =~ "25 microunits"
    assert html =~ "Initial verified usage"
    assert html =~ "0 microunits"
    assert html =~ "2 · effective charge shown above"
    assert html =~ "Selected attempt"
    assert html =~ "Token reports and reservations are separate"
    refute html =~ "Unknown"

    html =
      render_component(&Components.operation_budget/1,
        budget: Map.delete(budget, :original_usage_microunits)
      )

    assert html =~ "Unknown"
    refute html =~ "0 microunits"
  end
end
