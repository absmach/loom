# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.NavigationTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  defp fixture(target, title) do
    {:ok, access} = DashboardHost.Access.resolve_target(%{"demo_user" => "operator"}, target)
    definition = Loom.Testing.fixture() |> Map.put(:name, title)
    id = "navigation-#{System.unique_integer([:positive])}"
    command = Loom.Workflow.submission(definition, id, id, %{"mode" => "wait", "title" => title})
    {:ok, %{workflow_id: id}} = Loom.submit(access.instance, access.context, command)

    {:ok, run} =
      Loom.Testing.await_status(access.instance, access.context, id, :waiting_for_approval)

    {access, run}
  end

  defp url(target, id), do: "/loom/runs/#{id}?workspace=#{target}"

  test "scope and instance choices isolate runs and retain selectors through links and filters" do
    {studio, a} = fixture("studio", "Only Studio navigation")
    {review, b} = fixture("review", "Only Review navigation")
    {sandbox, c} = fixture("sandbox", "Only Sandbox navigation")
    assert studio.instance == review.instance
    refute studio.context.scope == review.context.scope
    refute studio.instance == sandbox.instance

    for {target, run, excluded} <- [{"studio", a, b}, {"review", b, a}, {"sandbox", c, a}] do
      {:ok, view, _} = live(build_conn(), "/loom?workspace=#{target}")
      assert has_element?(view, "#workspace-navigation[phx-auto-recover='ignore']")
      assert has_element?(view, "#workspace-select option[value='#{target}'][selected]")
      assert has_element?(view, "#run-#{run.workflow_id}")
      refute has_element?(view, "#run-#{excluded.workflow_id}")
      assert has_element?(view, "#run-#{run.workflow_id} a[href*='list_workspace=#{target}']")
      view |> form("#run-filters", filters: %{q: "Only", status: ""}) |> render_change()

      assert URI.decode_query(URI.parse(assert_patch(view)).query)["workspace"] == target

      assert has_element?(view, "#run-#{run.workflow_id}")
      {:ok, detail, _} = live(build_conn(), url(target, run.workflow_id))
      assert has_element?(detail, ".loom-back[href='/loom?workspace=#{target}']")
      detail |> element("[data-step='draft']") |> render_click()
      patch = assert_patch(detail)
      assert URI.decode_query(URI.parse(patch).query)["workspace"] == target
      assert has_element?(detail, "#attempt-artifacts a[href$='workspace=#{target}']")
      {:ok, reopened, _} = live(build_conn(), patch)
      assert has_element?(reopened, "#attempt-evidence")
      {:ok, forbidden, _} = live(build_conn(), url(target, excluded.workflow_id))
      assert has_element?(forbidden, ".loom-error")
      refute has_element?(forbidden, "#attempt-evidence")
    end
  end

  test "switching from a reviewed action clears commands, evidence and subscriptions" do
    {access, run} = fixture("review", "Switch reviewed action")
    {:ok, view, _} = live(build_conn(), url("review", run.workflow_id))
    view |> element("#action-approve") |> render_click()
    assert has_element?(view, "#action-confirmation")
    subscription = :sys.get_state(view.pid).socket.assigns.subscription
    assert is_pid(subscription)
    ref = Process.monitor(subscription)
    render_change(view, "switch_workspace", %{"workspace" => "sandbox"})
    assert_patch(view, "/loom?workspace=sandbox")
    assert_receive {:DOWN, ^ref, :process, ^subscription, _}, 1000
    refute has_element?(view, "#action-confirmation")
    refute has_element?(view, "#step-inspector")
    render_submit(view, "confirm_action", %{})

    assert {:ok, %{status: :waiting_for_approval}} =
             Loom.get(access.instance, access.context, run.workflow_id)
  end

  test "reselecting the current workspace also discards the open run and confirmation" do
    {access, run} = fixture("review", "Reselect workspace")
    {:ok, view, _} = live(build_conn(), url("review", run.workflow_id))
    view |> element("#action-approve") |> render_click()
    render_change(view, "switch_workspace", %{"workspace" => "review"})
    assert_patch(view, "/loom?workspace=review")
    assert has_element?(view, "#runs-table")
    refute has_element?(view, "#step-inspector")
    refute has_element?(view, "#action-confirmation")
    render_submit(view, "confirm_action", %{})

    assert {:ok, %{status: :waiting_for_approval}} =
             Loom.get(access.instance, access.context, run.workflow_id)
  end

  test "revoked membership clears data and saved links while preserving other choices" do
    {access, run} = fixture("review", "Revoked workspace")
    draft = hd(run.steps)

    artifact =
      DashboardHost.Artifacts.path(%{
        workflow_id: run.workflow_id,
        step_id: "draft",
        attempt_id: hd(draft.attempts).attempt_id
      }) <> "?workspace=review"

    assert get(build_conn(), artifact) |> response(200)

    assert get(build_conn(), String.replace(artifact, "workspace=review", "workspace=studio"))
           |> response(404)

    {:ok, detail, _} = live(build_conn(), url("review", run.workflow_id))
    {:ok, index, _} = live(build_conn(), "/loom?workspace=review")
    detail |> element("#action-approve") |> render_click()
    Application.put_env(:dashboard_host, :hidden_workspaces, ["review"])
    on_exit(fn -> Application.delete_env(:dashboard_host, :hidden_workspaces) end)
    # Confirm immediately, before the next periodic refresh.
    render_submit(detail, "confirm_action", %{})
    send(index.pid, :refresh)
    assert has_element?(detail, ".loom-error")
    assert has_element?(index, ".loom-error")

    for view <- [detail, index] do
      refute has_element?(view, "#action-confirmation")
      refute has_element?(view, "#attempt-artifacts")
      refute has_element?(view, "#api-telemetry")
      refute has_element?(view, "#runs-table")
      refute has_element?(view, "#workspace-select option[value='review']")
      assert has_element?(view, "#workspace-select option[value='studio']")
    end

    assert get(build_conn(), artifact) |> response(404)

    assert {:ok, %{status: :waiting_for_approval}} =
             Loom.get(access.instance, access.context, run.workflow_id)

    render_change(index, "switch_workspace", %{"workspace" => "studio"})
    assert_patch(index, "/loom?workspace=studio")
    assert has_element?(index, "#runs-table")
  end

  test "unknown and malformed selectors never fall back to default authority" do
    for query <- [
          "workspace=missing",
          "workspace=",
          "workspace[x]=studio",
          "workspace=" <> String.duplicate("x", 65)
        ] do
      {:ok, view, _} = live(build_conn(), "/loom?" <> query)
      assert has_element?(view, ".loom-error")
      refute has_element?(view, "#run-aggregate")
    end

    conn = build_conn() |> init_test_session(%{"demo_user" => "intruder"})
    {:ok, denied, _} = live(conn, "/loom?workspace=studio")
    refute has_element?(denied, "#workspace-navigation")
    assert has_element?(denied, ".loom-error")
  end

  test "pagination is scoped and all list controls preserve the workspace" do
    for n <- 1..21, do: fixture("review", "Navigation page #{n}")
    {:ok, view, _} = live(build_conn(), "/loom?workspace=review&q=Navigation+page")
    view |> element(".loom-pagination a", "Next page") |> render_click()
    next = assert_patch(view)
    assert URI.decode_query(URI.parse(next).query)["workspace"] == "review"
    assert has_element?(view, ".loom-pagination", "1 runs shown")
    view |> element(".loom-pagination a", "First page") |> render_click()
    assert URI.decode_query(URI.parse(assert_patch(view)).query)["workspace"] == "review"
    range = Map.take(:sys.get_state(view.pid).socket.assigns.params, ["from", "to"])
    view |> element("a", "Clear filters") |> render_click()
    cleared = URI.decode_query(URI.parse(assert_patch(view)).query)
    assert cleared["workspace"] == "review"
    assert cleared["view"] == "all"
    assert Map.take(cleared, ["from", "to"]) == range
    refute Map.has_key?(cleared, "q")
    refute Map.has_key?(cleared, "cursor")

    view
    |> form("#run-range", range: %{from: "2000-01-01T00:00:00", to: "2000-01-02T00:00:00"})
    |> render_submit()

    assert URI.decode_query(URI.parse(assert_patch(view)).query)["workspace"] == "review"
    view |> element("a", "Latest 24 hours") |> render_click()

    assert query(assert_patch(view)) == %{
             "view" => "all",
             "workspace" => "review",
             "columns" => "version,elapsed,created"
           }
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns
  defp query(url), do: URI.decode_query(URI.parse(url).query || "")

  defp href(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("href")
    |> hd()
  end

  test "paged cohort survives selection, filters, copied detail bookmarks and return" do
    for n <- 1..21, do: fixture("review", "UX02 investigation #{n}")

    {:ok, list, _} =
      live(
        build_conn(),
        "/loom?workspace=review&q=UX02+investigation&status=waiting_for_approval"
      )

    list |> element(".loom-pagination a", "Next page") |> render_click()
    cohort = query(assert_patch(list))
    detail_url = href(list, ".loom-run-name")
    assert query(detail_url)["list_cursor"] == cohort["cursor"]
    {:ok, detail, _} = live(build_conn(), detail_url)
    detail |> element("[data-step='draft']") |> render_click()
    assert query(assert_patch(detail))["list_q"] == "UX02 investigation"
    detail |> element(".loom-attempt-link") |> render_click()
    attempt_url = assert_patch(detail)
    expected = assigns(detail).evidence.attempt_id
    detail |> form("#log-filters", logs: %{q: "draft"}) |> render_change()
    filtered = assert_patch(detail)

    render_patch(
      detail,
      Loom.Dashboard.Live.run_path(
        "/loom",
        assigns(detail).run.workflow_id,
        query(filtered) |> Map.put("tab", "output")
      )
    )

    bookmark = assert_patch(detail)
    {:ok, reopened, _} = live(build_conn(), bookmark)
    assert assigns(reopened).evidence.attempt_id == expected
    assert assigns(reopened).params["log_q"] == "draft"
    assert query(attempt_url)["attempt"] == expected
    return_url = href(reopened, ".loom-back")
    assert query(return_url) == cohort
    {:ok, returned, _} = live(build_conn(), return_url)
    assert has_element?(returned, ".loom-pagination", "1 runs shown")
    assert has_element?(returned, "#run-#{assigns(reopened).run.workflow_id}")
    assert has_element?(reopened, ".loom-run-meta", "Created")
    assert has_element?(reopened, ".loom-run-meta", "Total elapsed")
    assert has_element?(reopened, "#run-timing-scope", "waiting")
    assert has_element?(reopened, ".loom-evidence-meta", "Queue wait")
  end

  test "same-target presentation retains command identity but changing step or run clears it" do
    {_, run} = fixture("review", "UX02 confirmation")
    {_, other} = fixture("review", "UX02 other confirmation")
    {:ok, view, _} = live(build_conn(), url("review", run.workflow_id))
    view |> element("#action-approve") |> render_click()
    pending = assigns(view).pending_action

    for tab <- ~w(logs output decisions usage history execution) do
      render_patch(view, url("review", run.workflow_id) <> "&tab=" <> tab)
      assert_patch(view)
      assert assigns(view).pending_action == pending
      assert has_element?(view, "#action-confirmation")
    end

    render_patch(view, url("review", run.workflow_id) <> "&step=draft")
    assert_patch(view)
    refute has_element?(view, "#action-confirmation")
    render_patch(view, url("review", run.workflow_id))
    assert_patch(view)
    view |> element("#action-approve") |> render_click()
    render_patch(view, url("review", other.workflow_id))
    assert_patch(view)
    refute has_element?(view, "#action-confirmation")
  end

  test "stale confirmations remain bound and cannot submit after presentation navigation" do
    {access, run} = fixture("review", "UX02 stale confirmation")
    {:ok, view, _} = live(build_conn(), url("review", run.workflow_id) <> "&step=accept")
    view |> element("#action-approve") |> render_click()
    pending = assigns(view).pending_action

    {:ok, _} =
      Loom.cancel(
        access.instance,
        access.context,
        Loom.Workflow.cancellation(run, "ux02-stale", "Cancelled externally")
      )

    {:ok, _} =
      Loom.Testing.await_status(access.instance, access.context, run.workflow_id, :cancelled)

    render_patch(view, url("review", run.workflow_id) <> "&step=accept&tab=history")
    assert_patch(view)
    assert assigns(view).pending_action.command == pending.command
    assert has_element?(view, "#confirm-action button[type=submit][disabled]")
    render_submit(view, "confirm_action", %{})
    refute has_element?(view, "#action-confirmation")

    assert {:ok, %{status: :cancelled}} =
             Loom.get(access.instance, access.context, run.workflow_id)
  end

  test "unknown step bookmarks do not silently select an actionable fallback" do
    {_, run} = fixture("review", "UX02 unknown step")
    {:ok, view, _} = live(build_conn(), url("review", run.workflow_id) <> "&step=missing")
    assert has_element?(view, ".loom-error")
    refute has_element?(view, "#action-approve")
  end

  test "a prepared command with a lost acknowledgement survives navigation and replays once" do
    {access, run} = fixture("review", "UX02 lost acknowledgement")
    {:ok, view, _} = live(build_conn(), url("review", run.workflow_id) <> "&step=accept")
    view |> element("#action-approve") |> render_click()
    pending = assigns(view).pending_action
    {:ok, command} = Loom.Dashboard.Actions.prepare(DashboardHost.Access, access, pending, nil)
    {:ok, _} = Loom.Dashboard.Actions.dispatch(access, :approve, command)

    {:ok, _} =
      Loom.Testing.await_status(access.instance, access.context, run.workflow_id, :completed)

    # Simulate the already-prepared command retained when its acknowledgement is lost.
    :sys.replace_state(view.pid, fn state ->
      %{
        state
        | socket:
            Phoenix.Component.assign(state.socket, pending_action: %{pending | prepared: command})
      }
    end)

    render_patch(view, url("review", run.workflow_id) <> "&step=accept&tab=history")
    assert_patch(view)
    assert assigns(view).pending_action.prepared == command
    assert has_element?(view, "#confirm-action", "Retry confirmation")
    view |> form("#confirm-action") |> render_submit()
    refute has_element?(view, "#action-confirmation")

    assert {:ok, %{events: [event]}} =
             Loom.events(access.instance, access.context, run.workflow_id,
               types: ["workflow_gate_decided"]
             )

    assert event.data["command_id"] == command.command_id
  end

  test "invalid returned cursors fail visibly and first page retains the cohort" do
    {:ok, view, _} = live(build_conn(), "/loom?workspace=review&q=cursor+cohort&cursor=invalid")
    assert has_element?(view, "#cohort-error", "does not match")
    view |> element(".loom-pagination a", "First page") |> render_click()
    returned = query(assert_patch(view))
    assert returned["q"] == "cursor cohort"
    assert returned["workspace"] == "review"
    refute Map.has_key?(returned, "cursor")
    refute has_element?(view, "#cohort-error")
  end

  test "deadline failure shows its recorded workflow reason independently of the history page" do
    {:ok, access} = DashboardHost.Access.resolve_target(%{"demo_user" => "operator"}, "review")
    definition = Loom.Testing.fixture() |> put_in([:limits, :max_duration_ms], 1500)
    id = "ux02-deadline-#{System.unique_integer([:positive])}"

    command =
      Loom.Workflow.submission(definition, id, id, %{
        "mode" => "wait",
        "title" => "Deadline evidence"
      })

    {:ok, %{workflow_id: id}} = Loom.submit(access.instance, access.context, command)
    {:ok, run} = Loom.Testing.await_status(access.instance, access.context, id, :failed)
    {:ok, view, _} = live(build_conn(), url("review", id) <> "&event_after=#{run.revision}")
    assert has_element?(view, ".loom-callout", "Recorded stop reason: deadline_exceeded")
    refute has_element?(view, ".loom-callout", "An operation failed")
    view |> element(".loom-callout a", "Inspect recorded history") |> render_click()
    bookmark = assert_patch(view)
    assert query(bookmark)["tab"] == "execution"
    assert query(bookmark)["history"] == "1"
    assert has_element?(view, "#event-history", "Deadline exceeded")
  end
end
