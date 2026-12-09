# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.UsageEvidenceTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  @tag :budget
  test "cohort contributor paging, exact links, corrections and revoked reads stay coherent" do
    title = "Usage contributors #{System.unique_integer([:positive])}"
    context = DashboardHost.Demo.context()

    for _ <- 1..14 do
      {:ok, %{workflow_id: id}} = DashboardHost.Demo.submit(title, "wait", 0)
      {:ok, _} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :waiting_for_approval)
    end

    url = Loom.Dashboard.Live.path("/loom", %{"view" => "usage", "q" => title})
    {:ok, view, _} = live(build_conn(), url)
    assert has_element?(view, "#usage-coverage", "28 stored attempts")
    assert has_element?(view, "#usage-contributors", "Showing 25 attempts")
    view |> element("#usage-contributors a", "Next attempts") |> render_click()
    next = assert_patch(view)
    assert URI.decode_query(URI.parse(next).query)["usage_cursor"] != ""
    assert has_element?(view, "#usage-contributors", "Showing 3 attempts")
    view |> element("#usage-contributors tbody tr:first-child a") |> render_click()
    selected = assert_patch(view)
    query = URI.decode_query(URI.parse(selected).query)
    assert query["tab"] == "usage" and query["attempt"] != ""
    assert query["list_usage_cursor"] != ""
    assert has_element?(view, "#usage-settlements", "Original verified charge")
    assert has_element?(view, "#usage-settlements a", "redacted JSON")
    {:ok, reopened, _} = live(build_conn(), selected)
    assert has_element?(reopened, "#selected-usage")
    assert has_element?(reopened, "#measurement-contributors tbody tr")

    [back] =
      reopened
      |> element(".loom-back")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("a")
      |> LazyHTML.attribute("href")

    reopened |> element(".loom-back") |> render_click()
    assert_redirect(reopened, back)
    {:ok, reopened, _} = live(build_conn(), back)
    assert URI.decode_query(URI.parse(back).query)["usage_cursor"] == query["list_usage_cursor"]
    assert has_element?(reopened, "#usage-contributors", "Showing 3 attempts")

    id = selected |> URI.parse() |> Map.fetch!(:path) |> String.split("/") |> List.last()
    {:ok, run} = Loom.get(DashboardHost.Loom, context, id)

    {:ok, command} =
      Loom.Workflow.usage_correction(
        run,
        query["step"],
        query["attempt"],
        "ui-correction-#{System.unique_integer([:positive])}",
        5,
        "synthetic-correction-#{System.unique_integer([:positive])}",
        "Synthetic correction"
      )

    {:ok, _} = Loom.correct_usage(DashboardHost.Loom, context, command)
    send(reopened.pid, :refresh)
    assert has_element?(reopened, "#usage-total strong", "5")
    assert has_element?(reopened, "#usage-contributors", "readable cohort changed")
    refute has_element?(reopened, "#usage-contributors tbody")
    reopened |> element("#usage-contributors a", "First page") |> render_click()
    assert_patch(reopened)
    assert has_element?(reopened, "#usage-contributors", "Showing 25 attempts")
    Application.put_env(:dashboard_host, :allow_reads, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_reads) end)
    send(reopened.pid, :refresh)
    refute has_element?(reopened, "#usage-contributors")
    refute has_element?(reopened, "#usage-total")
  end
end
