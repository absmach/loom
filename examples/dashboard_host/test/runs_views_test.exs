# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.RunsViewsTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  test "tabs load only their own projections on refresh and keep the cohort" do
    {:ok, view, _} =
      live(build_conn(), "/loom?q=tab-fixture&from=2026-01-01T00:00:00&to=2026-12-31T00:00:00")

    pid = view.pid
    calls = [:list, :history, :executors, :telemetry, :capacity, :outstanding_capacity, :budget]
    for call <- calls, do: :erlang.trace_pattern({Loom, call, :_}, true, [:local])
    :erlang.trace(pid, true, [:call, {:tracer, self()}])

    try do
      send(pid, :refresh)
      render(view)
      delivered = :erlang.trace_delivered(pid)
      assert_receive {:trace_delivered, ^pid, ^delivered}
      assert_receive {:trace, ^pid, :call, {Loom, :list, [_, _, opts]}}
      refute opts[:include_execution]
      refute opts[:include_usage]

      for call <- calls -- [:list] do
        refute_receive {:trace, ^pid, :call, {Loom, ^call, _}}, 0
      end

      refute has_element?(view, "#execution-capacity")
      refute has_element?(view, "#cohort-usage")
      refute has_element?(view, "#finish-history")
      assert has_element?(view, "#runs-view-all[aria-current='page']")

      view |> element("#runs-view-metrics") |> render_click()
      assert_receive {:trace, ^pid, :call, {Loom, :history, _}}
      assert has_element?(view, "#finish-history")
      refute has_element?(view, "#runs-table")
      open_view(view, "usage")
      assert has_element?(view, "#cohort-usage")
      refute has_element?(view, "#finish-history")
      view |> element("#usage-runs-back") |> render_click()
      open_view(view, "execution")
      assert_receive {:trace, ^pid, :call, {Loom, :telemetry, _}}
      assert has_element?(view, "#execution-capacity")
      assert has_element?(view, "#capacity-control")
      refute has_element?(view, "#budget-control")
      assert :sys.get_state(pid).socket.assigns.params["q"] == "tab-fixture"
      assert :sys.get_state(pid).socket.assigns.params["from"] == "2026-01-01T00:00:00"
    after
      :erlang.trace(pid, false, [:call])
      for call <- calls, do: :erlang.trace_pattern({Loom, call, :_}, false, [:local])
    end
  end

  test "old receipt bookmarks reveal their owning view and explicit selection wins" do
    for {key, tab} <- [{"batch", "all"}, {"budget", "usage"}] do
      {:ok, view, _} = live(build_conn(), "/loom?#{key}=unknown-receipt")
      assert has_element?(view, "#runs-collection[data-view='#{tab}']")
      if tab == "usage", do: view |> element("#usage-runs-back") |> render_click()
      view |> element("#runs-view-metrics") |> render_click()
      assert :sys.get_state(view.pid).socket.assigns.params[key] == "unknown-receipt"
    end

    for key <- ["capacity", "outstanding"] do
      assert {:error, {:live_redirect, %{to: path}}} =
               live(build_conn(), "/loom?#{key}=unknown-receipt&workspace=studio")

      assert path =~ "/loom/execution?"
      assert path =~ "#{key}=unknown-receipt"
      assert path =~ "workspace=studio"
      {:ok, view, _} = live(build_conn(), path)
      assert has_element?(view, "#capacity-nav[aria-current='page']")
    end

    {:ok, invalid, _} = live(build_conn(), "/loom?view=unknown&budget=receipt")
    assert has_element?(invalid, "#runs-view-all[aria-current='page']")
  end

  test "reviewed control stays bound across resource pages without submitting, then clears on scope change" do
    {:ok, view, _} = live(build_conn(), "/loom/execution?resource_tab=capacity")
    view |> element("#capacity-edit") |> render_click()

    view
    |> form("#capacity-form", capacity: %{max_workers: "2", reason: "Review across views"})
    |> render_submit()

    command = :sys.get_state(view.pid).socket.assigns.capacity.command
    assert command
    view |> element("#execution-nav") |> render_click()
    send(view.pid, :refresh)
    render(view)
    state = :sys.get_state(view.pid).socket.assigns.capacity
    assert state.command == command
    refute state.confirmed
    refute state.busy
    refute has_element?(view, "#capacity-control")
    view |> element("#capacity-nav") |> render_click()
    assert has_element?(view, "#capacity-preview-panel")
    assert :sys.get_state(view.pid).socket.assigns.capacity.command == command
    render_patch(view, "/loom/execution?resource_tab=capacity&workspace=sandbox")
    assert :sys.get_state(view.pid).socket.assigns.capacity.command == nil
  end

  test "filter and range submissions retain the active view and receipt bookmark" do
    {:ok, view, _} = live(build_conn(), "/loom?view=usage&budget=unknown-receipt")
    view |> form("#run-filters", filters: %{q: "changed", status: "failed"}) |> render_change()
    assert has_element?(view, "#runs-collection[data-view='usage']")

    view
    |> form("#run-range", range: %{from: "2026-01-01T00:00:00", to: "2026-12-31T00:00:00"})
    |> render_submit()

    params = :sys.get_state(view.pid).socket.assigns.params
    assert params["view"] == "usage"
    assert params["budget"] == "unknown-receipt"
    assert params["q"] == "changed"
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
