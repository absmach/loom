# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.RunCollectionTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint
  defp state(view), do: :sys.get_state(view.pid).socket.assigns

  defp submit(name) do
    {:ok, %{workflow_id: id}} = DashboardHost.Demo.submit(name)

    {:ok, run} =
      Loom.Testing.await_status(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        id,
        :waiting_for_approval
      )

    run
  end

  defp open(name, extra \\ %{}) do
    now = DateTime.utc_now()

    params =
      Map.merge(
        %{
          "q" => name,
          "from" => DateTime.to_iso8601(DateTime.add(now, -3600)) |> String.trim_trailing("Z"),
          "to" => DateTime.to_iso8601(DateTime.add(now, 3600)) |> String.trim_trailing("Z")
        },
        extra
      )

    {:ok, view, _} = live(build_conn(), "/loom?" <> URI.encode_query(params))
    view
  end

  defp poll(view) do
    send(view.pid, :refresh)
    render(view)
  end

  test "new results wait for explicit refresh and existing row identity stays put" do
    name = "ux04-stable-#{System.unique_integer([:positive])}"
    first = submit(name)
    view = open(name)
    assert Enum.map(state(view).runs, & &1.workflow_id) == [first.workflow_id]
    second = submit(name)
    poll(view)
    assert Enum.map(state(view).runs, & &1.workflow_id) == [first.workflow_id]
    assert has_element?(view, "#runs-new-results")
    refute has_element?(view, "#run-#{second.workflow_id}")
    view |> element("#refresh-runs") |> render_click()
    assert Enum.map(state(view).runs, & &1.workflow_id) == [second.workflow_id, first.workflow_id]
    refute has_element?(view, "#runs-new-results")
  end

  test "changed selected run becomes a safe placeholder and other selection survives" do
    name = "ux04-selection-#{System.unique_integer([:positive])}"
    first = submit(name)
    second = submit(name)
    view = open(name, %{"status" => "waiting_for_approval"})

    for run <- [first, second],
        do: view |> element("#bulk-select-#{run.workflow_id}") |> render_click()

    assert map_size(state(view).bulk.selection) == 2

    assert {:ok, _} =
             Loom.cancel(DashboardHost.Loom, DashboardHost.Demo.context(), %{
               schema_version: 1,
               command_id: "ux04-cancel-#{first.workflow_id}",
               workflow_id: first.workflow_id,
               expected_revision: first.revision,
               reason: "UX04 fixture"
             })

    poll(view)
    assert Map.keys(state(view).bulk.selection) == [second.workflow_id]
    assert state(view).bulk.notice =~ "Removed 1"
    assert has_element?(view, "#run-#{first.workflow_id}[data-outside=true]")
    refute has_element?(view, "#run-#{first.workflow_id} a")
    refute has_element?(view, "#bulk-select-#{first.workflow_id}")

    render_click(view, "bulk_toggle", %{
      "id" => first.workflow_id,
      "revision" => to_string(first.revision)
    })

    assert Map.keys(state(view).bulk.selection) == [second.workflow_id]
  end

  test "portable views accept scoped filters and columns, never receipts or page tokens" do
    view = open("ux04-portable", %{"columns" => "revision,updated,payload"})
    assert state(view).params["columns"] == "updated,revision"
    scope = state(view).preference_scope

    saved = %{
      "q" => "restored",
      "columns" => "policy",
      "view" => "usage",
      "workspace" => "sandbox",
      "batch" => "receipt",
      "cursor" => "untrusted",
      "authority_ref" => "secret"
    }

    render_click(view, "apply_run_view", %{"scope" => "foreign", "params" => saved})
    assert state(view).params["q"] == "ux04-portable"
    render_click(view, "apply_run_view", %{"scope" => scope, "params" => saved})
    assert state(view).params["q"] == "restored"
    assert state(view).params["columns"] == "policy"
    assert state(view).params["view"] == "usage"
    assert state(view).params["workspace"] != "sandbox"
    assert state(view).params["batch"] in [nil, ""]
    assert state(view).params["cursor"] in [nil, ""]
    render_patch(view, "/loom?workspace=sandbox")
    refute state(view).preference_scope == scope
    render_click(view, "apply_run_view", %{"scope" => scope, "params" => saved})
    assert state(view).params["q"] == ""
  end

  test "column layout survives tabs and run return context" do
    name = "ux04-columns-#{System.unique_integer([:positive])}"
    submit(name)
    view = open(name)

    render_change(view, "run_columns", %{
      "columns" => %{"_none" => "1", "updated" => "1", "revision" => "1", "payload" => "1"}
    })

    assert state(view).params["columns"] == "updated,revision"
    assert has_element?(view, "#runs-table th[data-column=updated]")
    refute has_element?(view, "#runs-table th[data-column=created]")
    open_view(view, "usage")
    assert state(view).params["columns"] == "updated,revision"

    view
    |> element(
      if(has_element?(view, "#usage-runs-back"), do: "#usage-runs-back", else: "#runs-view-all")
    )
    |> render_click()

    assert has_element?(view, ".loom-run-name[href*='list_columns=updated%2Crevision']")
    render_change(view, "run_columns", %{"columns" => %{"_none" => "1"}})
    assert state(view).params["columns"] == "none"
    refute has_element?(view, "#runs-table th[data-column]")
    open_view(view, "usage")

    view
    |> element(
      if(has_element?(view, "#usage-runs-back"), do: "#usage-runs-back", else: "#runs-view-all")
    )
    |> render_click()

    refute has_element?(view, "#runs-table th[data-column]")
  end

  test "held pages retain their cursor and explicit refresh adopts the new boundary" do
    previous = Application.get_env(:loom_dashboard, :collection_options)
    Application.put_env(:loom_dashboard, :collection_options, page_size: 2)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:loom_dashboard, :collection_options, previous),
        else: Application.delete_env(:loom_dashboard, :collection_options)
    end)

    name = "ux04-page-#{System.unique_integer([:positive])}"
    oldest = submit(name)
    middle = submit(name)
    newest = submit(name)
    view = open(name)
    boundary = state(view).next_cursor
    assert state(view).has_more
    incoming = submit(name)
    poll(view)
    assert state(view).next_cursor == boundary

    assert Enum.map(state(view).runs, & &1.workflow_id) == [
             newest.workflow_id,
             middle.workflow_id
           ]

    assert has_element?(view, "#run-#{middle.workflow_id}[data-outside=true]")
    view |> element(".loom-pagination a", "Next page") |> render_click()
    assert Enum.map(state(view).runs, & &1.workflow_id) == [oldest.workflow_id]
    view |> element(".loom-pagination a", "First page") |> render_click()

    assert Enum.map(state(view).runs, & &1.workflow_id) == [
             incoming.workflow_id,
             newest.workflow_id
           ]

    refute state(view).next_cursor == boundary
  end

  # The Usage and Execution views left the Runs tabs (they are their own pages);
  # their Runs links keep working and carry the current cohort.
  defp open_view(view, name) do
    params = :sys.get_state(view.pid).socket.assigns.params

    render_patch(
      view,
      Loom.Dashboard.Live.path("/loom", params |> Map.delete("id") |> Map.put("view", name))
    )
  end
end
