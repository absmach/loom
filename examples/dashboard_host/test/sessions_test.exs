# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.SessionsTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  setup do
    previous = Application.get_env(:loom_dashboard, :collection_options)
    Application.put_env(:loom_dashboard, :collection_options, page_size: 2)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:loom_dashboard, :collection_options, previous),
        else: Application.delete_env(:loom_dashboard, :collection_options)

      Application.delete_env(:dashboard_host, :allow_reads)
    end)

    session = %{
      namespace: "demo.conversation",
      id: "UX08/" <> Base.encode16(:crypto.strong_rand_bytes(8))
    }

    context = DashboardHost.Demo.context()

    for n <- 1..3 do
      d = Loom.Testing.fixture()
      d = %{d | name: "Session turn #{n}", steps: [hd(d.steps)]}
      id = "session-host-" <> Base.encode16(:crypto.strong_rand_bytes(8))

      cmd =
        Loom.Workflow.submission(d, id, id, %{
          "mode" => "wait",
          "title" => "Session turn #{n}",
          "delay_ms" => 0
        })
        |> Map.put(:session, session)

      {:ok, %{workflow_id: run}} = Loom.submit(DashboardHost.Loom, context, cmd)
      {:ok, _} = Loom.Testing.await_status(DashboardHost.Loom, context, run, :completed)
    end

    %{
      session: session,
      url: Loom.Dashboard.Sessions.detail_path("/loom", %{"workspace" => "studio"}, session)
    }
  end

  defp href(view, selector) do
    [path] =
      view
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("a")
      |> LazyHTML.attribute("href")

    path
  end

  test "session pages preserve exact membership and return context through run tabs and reload",
       t do
    {:ok, view, _} = live(build_conn(), t.url)
    assert has_element?(view, "#session-coverage", "3 readable runs")

    assert length(
             view
             |> element("#session-runs-table")
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("tbody tr")
             |> Enum.to_list()
           ) == 2

    view |> element(".loom-pagination a", "Next") |> render_click()
    page2 = assert_patch(view)
    assert URI.decode_query(URI.parse(page2).query)["session_cursor"] != ""
    target = href(view, "#session-runs-table tbody tr:first-child a")
    view |> element("#session-runs-table tbody tr:first-child a") |> render_click()
    assert_redirect(view, target)
    {:ok, run, _} = live(build_conn(), target)
    assert has_element?(run, "#run-session", t.session.id)
    assert has_element?(run, ".loom-back", "Back to session")
    run |> element("#run-tab-usage") |> render_click()
    selected = assert_patch(run)
    assert URI.decode_query(URI.parse(selected).query)["session_cursor"] != ""
    {:ok, reopened, _} = live(build_conn(), selected)
    back = href(reopened, ".loom-back")
    assert back == page2
    membership = href(reopened, "#run-session a")
    reopened |> element(".loom-back") |> render_click()
    assert_redirect(reopened, back)
    {:ok, returned, _} = live(build_conn(), back)
    assert has_element?(returned, "#session-runs-table", "Session turn 3")
    assert URI.decode_query(URI.parse(membership).query)["session_id"] == t.session.id
  end

  test "read revocation clears old member rows and counts; workspace switch drops session selection",
       t do
    {:ok, view, _} = live(build_conn(), t.url)
    assert has_element?(view, "#session-runs-table")
    Application.put_env(:dashboard_host, :allow_reads, false)
    send(view.pid, :refresh)
    render(view)
    assert has_element?(view, "#sessions-error")
    refute has_element?(view, "#session-runs-table")
    refute has_element?(view, "#session-coverage")
    Application.delete_env(:dashboard_host, :allow_reads)
    send(view.pid, :refresh)
    render(view)
    assert has_element?(view, "#session-runs-table")
    view |> element("#workspace-navigation") |> render_change(%{"workspace" => "review"})
    assert_patch(view, "/loom/sessions?workspace=review")
    assert has_element?(view, "#sessions-empty")
    refute has_element?(view, "#session-runs-table")

    {:ok, denied, _} =
      live(build_conn(), String.replace(t.url, "workspace=studio", "workspace=review"))

    assert has_element?(denied, "#sessions-error", "no currently readable runs")
  end

  test "stale or malformed page clears data and refresh starts at the first page", t do
    {:ok, view, _} = live(build_conn(), t.url <> "&session_cursor=invalid")
    assert has_element?(view, "#sessions-error", "readable runs changed")
    refute has_element?(view, "#session-runs-table")
    view |> element("#sessions-refresh") |> render_click()
    reset = assert_patch(view)
    refute URI.decode_query(URI.parse(reset).query)["session_cursor"]
    assert has_element?(view, "#session-runs-table")
  end
end
