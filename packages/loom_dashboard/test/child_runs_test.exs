# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.ChildRunsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Loom.Dashboard.ChildRuns

  test "child links navigate independently and unavailable targets expose no link" do
    html =
      render_component(&ChildRuns.rows/1,
        base: "/custom/loom",
        page: %{
          child_runs: [
            %{
              workflow_id: "child",
              availability: :available,
              name: "<unsafe>",
              status: :failed,
              parent_span_id: "span"
            },
            %{availability: :unavailable, ordinal: 2}
          ]
        },
        spans: [%{span_id: "span", name: "Delegate task"}]
      )

    assert html =~ "&lt;unsafe&gt;"
    assert html =~ "/custom/loom/runs/child?"
    assert html =~ "execution_view=timeline"
    assert html =~ "From Delegate task"
    assert html =~ "Child run unavailable"
    refute html =~ "loom-timing-span"
    refute html =~ "data-timing-attempt"
  end

  test "backlink selects exact parent attempt and span without copying child URL state" do
    parent = %{
      workflow_id: "parent",
      step_id: "review",
      attempt_id: "attempt-2",
      span_id: "call/a",
      availability: :available,
      name: "Parent"
    }

    params = %{
      "workspace" => "review",
      "list_workspace" => "review",
      "list_q" => "draft",
      "timeline_cursor" => "child-only",
      "wait" => "other",
      "command" => "secret"
    }

    path = ChildRuns.parent_path("/loom", parent, params)
    child_path = ChildRuns.child_path("/loom", %{workflow_id: "child"}, params)

    for link <- [path, child_path] do
      assert link =~ "workspace=review"
      assert link =~ "list_q=draft"
      refute link =~ "child-only"
      refute link =~ "wait="
      refute link =~ "secret"
    end

    assert path =~ "step=review"
    assert path =~ "attempt=attempt-2"
    assert path =~ "span=call%2Fa"
    assert path =~ "execution_view=timeline"
    html = render_component(&ChildRuns.parent/1, parent: parent, base: "/loom")
    assert html =~ "Parent run: Parent"

    hidden =
      render_component(&ChildRuns.parent/1, parent: %{availability: :unavailable}, base: "/loom")

    assert hidden =~ "Parent run evidence unavailable"
    refute hidden =~ "href="
    assert render_component(&ChildRuns.parent/1, parent: :null, base: "/loom") == ""
  end
end
