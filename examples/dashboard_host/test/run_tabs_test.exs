# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.RunTabsTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  defp fixture do
    {:ok, access} = DashboardHost.Access.resolve_target(%{"demo_user" => "operator"}, "review")
    id = "ux03-#{System.unique_integer([:positive])}"

    command =
      Loom.Workflow.submission(Loom.Testing.fixture(), id, id, %{
        "mode" => "wait",
        "title" => "Tabbed inspection"
      })

    {:ok, %{workflow_id: id}} = Loom.submit(access.instance, access.context, command)

    {:ok, run} =
      Loom.Testing.await_status(access.instance, access.context, id, :waiting_for_approval)

    {access, run}
  end

  defp url(run, query \\ ""), do: "/loom/runs/#{run.workflow_id}?workspace=review" <> query
  defp state(view), do: :sys.get_state(view.pid).socket.assigns

  defp tab(view, name) do
    view |> element("#run-tab-#{name}") |> render_click()
    assert_patch(view)
  end

  test "five tabs partition panels and preserve exact selections and return context" do
    {_, run} = fixture()
    attempt = hd(hd(run.steps).attempts).attempt_id

    {:ok, view, _} =
      live(
        build_conn(),
        url(
          run,
          "&step=draft&attempt=#{attempt}&list_workspace=review&list_view=usage&list_q=Tabbed"
        )
      )

    for name <- ~w(execution logs output decisions usage) do
      bookmark = tab(view, name)
      query = URI.decode_query(URI.parse(bookmark).query)
      assert query["step"] == "draft"
      assert query["attempt"] == attempt
      assert query["list_view"] == "usage"
      assert has_element?(view, "#run-#{name}:not([hidden])")

      for other <- ~w(execution logs output decisions usage) -- [name],
          do: assert(has_element?(view, "#run-#{other}[hidden]"))

      assert has_element?(view, ".loom-back[href*='q=Tabbed']")
    end

    refute has_element?(view, "#run-tab-history")
    refute has_element?(view, "#run-split-handle")
    assert has_element?(view, "#run-logs #live-activity")
    assert has_element?(view, "#run-output #attempt-inspection")
    assert has_element?(view, "#run-usage #operation-budget")
    assert has_element?(view, "#run-decisions #approval-history")
    assert has_element?(view, "#run-history #event-history")
    refute has_element?(view, "#run-execution #live-activity")
    refute has_element?(view, "#run-execution #attempt-inspection")
  end

  test "confirmation survives visible tab links with its original command identity" do
    {_, run} = fixture()
    {:ok, view, _} = live(build_conn(), url(run))
    assert has_element?(view, ".loom-run-header #action-approve")
    view |> element("#action-approve") |> render_click()
    pending = state(view).pending_action

    for name <- ~w(logs output usage decisions execution) do
      tab(view, name)
      assert state(view).pending_action == pending
      assert has_element?(view, "#action-confirmation")
    end

    view |> element(".loom-node[data-step=draft]") |> render_click()
    assert_patch(view)
    refute has_element?(view, "#action-confirmation")
  end

  test "candidate links open exact output and current gate links stay in Decisions" do
    {_, run} = fixture()
    {:ok, view, _} = live(build_conn(), url(run))
    tab(view, "decisions")
    assert has_element?(view, "#decision-target", "If approved")
    assert has_element?(view, "#decision-target", "Rejects this workflow")
    assert has_element?(view, "details.loom-decision-evidence:not([open])")
    view |> element("#candidate-evidence-links a") |> render_click()
    bookmark = assert_patch(view)
    query = URI.decode_query(URI.parse(bookmark).query)
    assert query["tab"] == "output"
    assert query["step"] == "review"

    assert query["attempt"] ==
             List.last(Enum.find(run.steps, &(&1.id == "review")).attempts).attempt_id

    assert has_element?(view, "#run-output:not([hidden]) #attempt-inspection")
    assert has_element?(view, "#output-verification", "Completion does not establish")
    assert has_element?(view, ".loom-inspection-panel[open] .loom-inspection-text")
    assert has_element?(view, ".loom-recorded-output:not([open])")
    {:ok, reopened, _} = live(build_conn(), bookmark)
    assert has_element?(reopened, "#run-output:not([hidden])")
  end

  test "empty and unavailable attempt tabs remain truthful for read-only viewers" do
    {_, run} = fixture()
    Application.put_env(:dashboard_host, :allow_actions, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_actions) end)
    {:ok, view, _} = live(build_conn(), url(run, "&tab=logs"))
    assert has_element?(view, "#run-logs .loom-empty-evidence", "Choose an operation")
    refute has_element?(view, ".loom-operator-actions")
    render_patch(view, url(run, "&step=draft&attempt=unavailable&tab=output"))
    assert_patch(view)

    assert has_element?(
             view,
             "#run-output .loom-empty-evidence",
             "bookmarked attempt is unavailable"
           )

    refute has_element?(view, "#attempt-inspection")
  end

  test "legacy comparison and event bookmarks select their owning tabs; fragment routing stays local" do
    {_, run} = fixture()
    {:ok, view, _} = live(build_conn(), url(run, "&event_after=1"))
    assert has_element?(view, "#run-execution:not([hidden]) #run-history #event-history")
    render_patch(view, url(run, "&step=draft&compare_attempt=missing"))
    assert_patch(view)
    assert has_element?(view, "#run-output:not([hidden])")
    render_hook(view, "reveal_fragment", %{"fragment" => "#captured-logs"})
    assert URI.decode_query(URI.parse(assert_patch(view)).query)["tab"] == "logs"
    render_hook(view, "reveal_fragment", %{"fragment" => "#event-5"})
    assert URI.decode_query(URI.parse(assert_patch(view)).query)["event_after"] == "4"
    assert has_element?(view, "#run-history:not([hidden]) #event-5")
    render_hook(view, "reveal_fragment", %{"fragment" => "https://elsewhere.invalid"})
    refute_patched(view)
  end
end
