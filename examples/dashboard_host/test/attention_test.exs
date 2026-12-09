# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.AttentionTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  # Other integration tests deliberately retain workflows. Follow the real oldest-
  # first pages rather than assuming this test's new issue is on the first page.
  defp find_issue(view, id, remaining \\ 50) do
    if !has_element?(view, "#attention-table tr[data-workflow='#{id}']") do
      assert remaining > 0
      view |> element(".loom-pagination a", "Next") |> render_click()
      assert_patch(view)
      find_issue(view, id, remaining - 1)
    end
  end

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
    find_issue(view, run.workflow_id)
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
             ".loom-back[href='#{Loom.Dashboard.Attention.path("/loom", params)}']",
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

  test "a ready capacity hold stays visible until explicit resume through the inspector" do
    {:ok, access} = DashboardHost.Access.resolve_target(%{"demo_user" => "operator"}, "sandbox")

    change = fn value ->
      {:ok, current} = Loom.outstanding_capacity(access.instance, access.context)

      command = %{
        schema_version: 1,
        command_id: "hold-control-#{System.unique_integer([:positive])}",
        expected_revision: current.revision,
        max_outstanding: value,
        reason: "Test admission hold"
      }

      Loom.set_outstanding_capacity(access.instance, access.context, command)
    end

    {:ok, initial} = Loom.outstanding_capacity(access.instance, access.context)
    on_exit(fn -> change.(initial.max_outstanding) end)
    {:ok, _} = change.(0)
    d = Loom.Testing.fixture()
    d = %{d | steps: [hd(d.steps)]} |> Map.put(:admission_policy, :suspend)
    id = "capacity-hold-#{System.unique_integer([:positive])}"

    {:ok, %{workflow_id: id}} =
      Loom.submit(access.instance, access.context, Loom.Workflow.submission(d, id, id, %{}))

    {:ok, run} = Loom.Testing.await_status(access.instance, access.context, id, :suspended)
    [hold] = run.admission_hold.holds
    {:ok, _} = change.(10)

    {:ok, inbox, _} =
      live(build_conn(), "/loom/attention?workspace=sandbox&issue_kind=capacity_blocked")

    assert has_element?(inbox, "#attention-table tr[data-workflow='#{id}']", "resume required")

    href =
      Loom.Dashboard.Attention.issue_path(
        "/loom",
        %{"workspace" => "sandbox", "issue_kind" => "capacity_blocked"},
        %{workflow_id: id, kind: :capacity_blocked, step_id: "draft", attempt_id: hold.attempt_id}
      )

    {:ok, view, _} = live(build_conn(), href)
    assert has_element?(view, "#admission-hold", "Current limits allow admission")

    assert has_element?(
             view,
             "#admission-hold-limits[href='/loom/execution?resource_tab=capacity&workspace=sandbox']"
           )

    view |> element("#action-resume") |> render_click()
    assert {:ok, %{status: :suspended}} = Loom.get(access.instance, access.context, id)
    render_submit(view, "confirm_action", %{})
    assert {:ok, _} = Loom.Testing.await_status(access.instance, access.context, id, :completed)
    send(inbox.pid, :refresh)
    refute has_element?(inbox, "#attention-table tr[data-workflow='#{id}']")
  end

  test "interactive samples opt into admission holds" do
    instance = DashboardHost.Loom
    context = DashboardHost.Demo.context()

    change = fn value ->
      {:ok, current} = Loom.outstanding_capacity(instance, context)

      Loom.set_outstanding_capacity(instance, context, %{
        schema_version: 1,
        command_id: "sample-hold-#{System.unique_integer([:positive])}",
        expected_revision: current.revision,
        max_outstanding: value,
        reason: "Validate interactive admission policy"
      })
    end

    {:ok, initial} = Loom.outstanding_capacity(instance, context)
    on_exit(fn -> change.(initial.max_outstanding) end)
    {:ok, _} = change.(0)
    id = DashboardHost.Demo.launch("Interactive hold", "wait", 0)
    {:ok, run} = Loom.Testing.await_status(instance, context, id, :suspended)
    assert run.admission_hold.policy == :suspend
    assert [%{kind: :capacity_blocked}] = run.admission_hold.holds

    assert {:ok, _} =
             Loom.cancel(
               instance,
               context,
               Loom.Workflow.cancellation(run, "close-sample-hold", "Fixture complete")
             )
  end

  @tag :budget
  test "budget hold reviews the exact denied operation and cancels through current authority" do
    {:ok, access} = DashboardHost.Access.resolve_target(%{"demo_user" => "operator"}, "review")
    d = Loom.Testing.fixture()

    d =
      %{
        d
        | steps: [%{hd(d.steps) | operation: "fixture.effect"}],
          limits: %{d.limits | max_cost_microunits: 0}
      }
      |> Map.put(:admission_policy, :suspend)

    id = "budget-hold-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

    {:ok, %{workflow_id: id}} =
      Loom.submit(access.instance, access.context, Loom.Workflow.submission(d, id, id, %{}))

    {:ok, run} = Loom.Testing.await_status(access.instance, access.context, id, :suspended)
    [hold] = run.admission_hold.holds

    {:ok, inbox, _} =
      live(build_conn(), "/loom/attention?workspace=review&issue_kind=budget_blocked")

    selector = "#attention-table tr[data-workflow='#{id}'] a.loom-button"
    assert has_element?(inbox, selector, "Review budget")

    [href] =
      inbox
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("a")
      |> LazyHTML.attribute("href")

    params = URI.decode_query(URI.parse(href).query)
    assert params["attempt"] == hold.attempt_id
    assert params["step"] == "draft"
    {:ok, view, _} = live(build_conn(), href)
    assert has_element?(view, "#admission-hold", "This limit is fixed")
    assert has_element?(view, "#attempt-evidence", "Not dispatched")
    refute has_element?(view, "#attempt-evidence", "No structured failure reason")
    assert has_element?(view, "#admission-hold-limits[href='/loom?view=usage&workspace=review']")

    assert has_element?(
             view,
             ".loom-back[href='/loom/attention?issue_kind=budget_blocked&workspace=review']"
           )

    refute has_element?(view, "#action-resume")
    view |> element("#action-cancel") |> render_click()
    Application.put_env(:dashboard_host, :allow_actions, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_actions) end)
    render_submit(view, "confirm_action", %{"action" => %{"reason" => "No longer needed"}})
    assert {:ok, %{status: :suspended}} = Loom.get(access.instance, access.context, id)
    Application.delete_env(:dashboard_host, :allow_actions)
    {:ok, next, _} = live(build_conn(), href)
    next |> element("#action-cancel") |> render_click()
    render_submit(next, "confirm_action", %{"action" => %{"reason" => "No longer needed"}})
    assert {:ok, _} = Loom.Testing.await_status(access.instance, access.context, id, :cancelled)
    send(inbox.pid, :refresh)
    refute has_element?(inbox, "#attention-table tr[data-workflow='#{id}']")
  end

  test "workspace changes retain the inbox and revocation clears its rows and counts" do
    {_, run} = fixture("review")

    {:ok, view, _} =
      live(build_conn(), "/loom/attention?workspace=review&issue_kind=approval_needed")

    find_issue(view, run.workflow_id)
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
