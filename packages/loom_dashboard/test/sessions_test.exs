# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.SessionsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Loom.Dashboard.{Sessions, RunNavigation}

  test "session return context survives step and tab navigation without carrying commands" do
    params = %{
      "workspace" => "review",
      "session_namespace" => "support",
      "session_id" => "a/b?c",
      "session_cursor" => "page",
      "sessions_cursor" => "catalog",
      "return_session" => "1",
      "command" => "private"
    }

    selected = RunNavigation.keep(params, [])
    assert selected["session_id"] == "a/b?c"
    assert selected["return_session"] == "1"
    refute Map.has_key?(selected, "command")
    assert Sessions.path("/host/loom", selected) =~ "/host/loom/sessions?"
    refute Sessions.index_path("/loom", params) =~ "session_id"
    assert Sessions.index_path("/loom", params) =~ "sessions_cursor=catalog"
    assert Sessions.run_path("/loom", params, %{workflow_id: "w"}) =~ "return_session=1"
  end

  test "unavailable pages clear rows and counts and keep a scoped reset link" do
    html =
      render_component(&Sessions.page/1,
        page: %{error: :stale_cursor, data: nil},
        base: "/loom",
        params: %{
          "workspace" => "review",
          "session_id" => "<script>",
          "session_namespace" => "support",
          "session_cursor" => "old"
        }
      )

    assert html =~ "readable runs changed"
    assert html =~ "&lt;script&gt;"
    refute html =~ "<script>"
    refute html =~ "session_cursor=old"
    refute html =~ "<tbody>"
    assert html =~ "workspace=review"
  end

  test "legacy runs have no inferred membership and host labels are escaped" do
    assert render_component(&Sessions.membership/1, session: :null, base: "/loom", params: %{})
           |> String.trim() == ""

    html =
      render_component(&Sessions.membership/1,
        session: %{namespace: "<host>", id: "a/b"},
        base: "/loom",
        params: %{"workspace" => "review"}
      )

    assert html =~ "&lt;host&gt;"
    assert html =~ "session_id=a%2Fb"
  end
end
