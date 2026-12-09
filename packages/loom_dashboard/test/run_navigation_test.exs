# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.RunNavigationTest do
  use ExUnit.Case, async: true
  alias Loom.Dashboard.{RunNavigation, Components, Live}

  test "return context round trips only bounded collection fields" do
    collection = %{
      "workspace" => "review",
      "view" => "usage",
      "from" => "2026-01-01T00:00:00",
      "to" => "2026-02-01T00:00:00",
      "q" => "audit",
      "status" => "failed",
      "cursor" => "opaque"
    }

    params =
      RunNavigation.from_list(
        Map.merge(collection, %{
          "batch" => "command",
          "return_to" => "https://elsewhere",
          "tab" => "history"
        })
      )

    assert RunNavigation.to_list(params) == collection

    assert RunNavigation.to_list(
             RunNavigation.from_list(%{"workspace" => nil, "q" => "default workspace"})
           )["q"] == "default workspace"

    unicode = %{"q" => String.duplicate("é", 64)}
    assert RunNavigation.to_list(RunNavigation.from_list(unicode)) == unicode
    refute Map.has_key?(params, "list_batch")
    refute Map.has_key?(params, "list_return_to")
    assert URI.parse(Live.path("/loom", RunNavigation.to_list(params))).path == "/loom"
    assert RunNavigation.context(Map.put(params, "workspace", "studio")) == %{}
  end

  test "malformed identities fail visibly instead of being truncated or falling back" do
    for bad <- [%{}, String.duplicate("x", 1025)] do
      params = %{"list_cursor" => bad, "list_q" => %{}, "list_from" => ["bad"]}
      assert RunNavigation.to_list(params) == %{"cursor" => "invalid!"}
    end

    assert RunNavigation.to_list(%{
             "workspace" => "review",
             "list_workspace" => "studio",
             "list_q" => "private"
           }) == %{"workspace" => "review"}
  end

  test "detail presentation keeps return context without carrying incompatible evidence selection" do
    params = %{
      "workspace" => "review",
      "list_workspace" => "review",
      "list_q" => "audit",
      "step" => "old",
      "attempt" => "old-attempt",
      "decision" => "12",
      "compare_attempt" => "baseline",
      "tab" => "logs",
      "log_q" => "warning",
      "activity_paused" => "1"
    }

    kept = RunNavigation.keep(params, [])
    assert kept["list_q"] == "audit"
    assert kept["log_q"] == "warning"
    assert kept["activity_paused"] == "1"
    refute Map.has_key?(kept, "step")
    refute Map.has_key?(kept, "attempt")
    refute Map.has_key?(kept, "decision")
    refute Map.has_key?(kept, "compare_attempt")
  end

  test "detail tab namespace normalizes explicit and legacy evidence bookmarks" do
    for tab <- ~w(execution logs output decisions usage),
        do: assert(RunNavigation.tab(%{"tab" => tab}) == tab)

    assert RunNavigation.tab(%{"tab" => "history"}) == "execution"
    assert RunNavigation.tab(%{}) == "execution"
    assert RunNavigation.tab(%{"tab" => %{}, "decision" => "12"}) == "execution"
    assert RunNavigation.tab(%{"view" => "usage"}) == "execution"
    assert RunNavigation.tab(%{"decision" => "12"}) == "decisions"
    assert RunNavigation.tab(%{"activity_q" => "tool"}) == "logs"
  end

  test "failure summaries never infer operation failure and missing timing stays unknown" do
    assert Components.run_reason(:failed) =~ "unavailable"
    refute Components.run_reason(:failed) =~ "An operation failed"

    assert Components.run_reason(:failed, %{
             type: "workflow_stopping",
             data: %{"reason" => "deadline_exceeded"}
           }) == "Recorded stop reason: deadline_exceeded"

    assert Components.queue_wait(%{queued_at_unix_ms: 1000, started_at_unix_ms: 1250}) == 250

    for times <- [
          %{queued_at_unix_ms: :null, started_at_unix_ms: 1250},
          %{queued_at_unix_ms: 1300, started_at_unix_ms: 1250}
        ] do
      assert Components.queue_wait(times) == nil
      assert Components.duration(Components.queue_wait(times)) == "—"
    end
  end

  test "attempt-bound confirmations require the same run, step, attempt and authority" do
    access = %{instance: :fixture, context: %{scope: "review"}}

    pending = %{
      binding: Loom.Dashboard.Actions.identity(access),
      step_id: "draft",
      command: %{workflow_id: "run", attempt_id: "attempt-1"}
    }

    current = %{
      access: access,
      run: %{workflow_id: "run"},
      selected: %{id: "draft"},
      evidence: %{attempt_id: "attempt-1"}
    }

    assert RunNavigation.same_target?(pending, current)

    for changed <- [
          %{current | run: %{workflow_id: "other"}},
          %{current | selected: %{id: "review"}},
          %{current | evidence: %{attempt_id: "attempt-2"}},
          %{current | evidence: nil},
          %{current | access: %{access | context: %{scope: "studio"}}}
        ],
        do: refute(RunNavigation.same_target?(pending, changed))
  end

  test "legacy evidence fragments only select bounded local panel names" do
    for {fragment, tab} <- [
          {"#captured-logs", "logs"},
          {"#attempt-artifacts", "output"},
          {"#evaluation-comparison-a", "output"},
          {"#approval-record", "decisions"},
          {"#operation-budget", "usage"},
          {"#event-12", "execution"},
          {"#workflow-graph", "execution"}
        ] do
      assert RunNavigation.fragment_tab(fragment) == tab
    end

    for fragment <- [
          "https://example.com",
          "//elsewhere",
          %{},
          "#event-" <> String.duplicate("x", 257)
        ] do
      assert RunNavigation.fragment_tab(fragment) == nil
    end
  end
end
