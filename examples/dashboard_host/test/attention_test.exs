defmodule DashboardHost.AttentionTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  defp fixture(target) do
    {:ok, access} = DashboardHost.Access.resolve_target(%{"demo_user" => "operator"}, target)
    id = "attention-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    definition = Loom.Testing.fixture() |> Map.put(:name, "Attention " <> id)

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        access.instance,
        access.context,
        Loom.Workflow.submission(definition, id, id, %{"mode" => "wait"})
      )

    {:ok, run} =
      Loom.Testing.await_status(access.instance, access.context, id, :waiting_for_approval)

    {access, run}
  end

  test "inbox ignores run date filters and links to the exact gate; old URLs remain run filters" do
    {access, run} = fixture("review")

    {:ok, view, _} =
      live(
        build_conn(),
        "/loom/attention?workspace=review&issue_kind=approval_needed&from=2000-01-01T00:00:00&to=2000-01-02T00:00:00"
      )

    selector = "#attention-table tr[data-workflow='#{run.workflow_id}']"
    assert has_element?(view, selector, "Approval needed")
    assert has_element?(view, "#attention-nav.is-active")
    refute has_element?(view, "#runs-collection")
    link = view |> element(selector <> " a.loom-button") |> render() |> LazyHTML.from_fragment()

    [{_, href}] =
      link |> LazyHTML.query("a") |> LazyHTML.attribute("href") |> Enum.map(&{:href, &1})

    params = URI.decode_query(URI.parse(href).query)
    assert params["step"] == "accept" and params["tab"] == "decisions"
    assert params["workspace"] == "review"
    {:ok, detail, _} = live(build_conn(), href)
    assert has_element?(detail, "#run-decisions")

    assert has_element?(
             detail,
             ".loom-back[href='/loom/attention?issue_kind=approval_needed&workspace=review']",
             "Back to inbox"
           )

    assert :sys.get_state(detail.pid).socket.assigns.selected.id == "accept"

    command = Loom.Workflow.cancellation(run, "inbox-resolve", "Resolve inbox fixture")
    {:ok, _} = Loom.cancel(access.instance, access.context, command)

    {:ok, _} =
      Loom.Testing.await_status(access.instance, access.context, run.workflow_id, :cancelled)

    send(view.pid, :refresh)
    refute has_element?(view, selector)

    {:ok, old, _} = live(build_conn(), "/loom?workspace=review&status=waiting_for_approval")
    assert has_element?(old, "#runs-collection")
    refute has_element?(old, "#attention-inbox")
    refute has_element?(old, "#attention-nav.is-active")
  end

  test "workspace changes retain the inbox and revocation clears its rows and counts" do
    {_, run} = fixture("review")

    {:ok, view, _} =
      live(build_conn(), "/loom/attention?workspace=review&issue_kind=approval_needed")

    assert has_element?(view, "#attention-table tr[data-workflow='#{run.workflow_id}']")
    render_change(view, "switch_workspace", %{"workspace" => "sandbox"})
    assert_patch(view, "/loom/attention?workspace=sandbox")
    assert has_element?(view, "#attention-inbox")
    refute has_element?(view, "#attention-table tr[data-workflow='#{run.workflow_id}']")
    render_change(view, "switch_workspace", %{"workspace" => "review"})
    assert_patch(view, "/loom/attention?workspace=review")
    Application.put_env(:dashboard_host, :hidden_workspaces, ["review"])
    on_exit(fn -> Application.delete_env(:dashboard_host, :hidden_workspaces) end)
    send(view.pid, :refresh)
    assert has_element?(view, ".loom-error")
    refute has_element?(view, "#attention-inbox")
  end

  test "a query bound failure removes stale counts and does not claim an empty inbox" do
    fixture("review")
    fixture("review")
    prior = Application.get_env(:loom_dashboard, :collection_options)
    Application.put_env(:loom_dashboard, :collection_options, scan_limit: 1)

    on_exit(fn ->
      if prior,
        do: Application.put_env(:loom_dashboard, :collection_options, prior),
        else: Application.delete_env(:loom_dashboard, :collection_options)
    end)

    {:ok, view, html} =
      live(build_conn(), "/loom/attention?workspace=review&issue_kind=approval_needed")

    assert has_element?(view, ".loom-error")
    refute has_element?(view, "#attention-inbox")
    refute html =~ "Choose a narrower time range"
  end
end
