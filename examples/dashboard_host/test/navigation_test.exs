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
      assert has_element?(view, "a[href='#{url(target, run.workflow_id)}']")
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
    assert_patch(view, "/loom?view=all&workspace=review")
  end
end
