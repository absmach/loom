defmodule DashboardHost.RunControlsTest do
  # Pause, unpause and rewind from the run page, and pausing every run a list
  # search selects, through the dashboard against a real Loom instance.
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  defp waiting(title) do
    {:ok, %{workflow_id: id}} = DashboardHost.Demo.submit(title)

    {:ok, run} =
      Loom.Testing.await_status(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        id,
        :waiting_for_approval
      )

    run
  end

  defp get(id) do
    {:ok, run} = Loom.get(DashboardHost.Loom, DashboardHost.Demo.context(), id)
    run
  end

  defp act(view, action, form) do
    view |> element("#action-#{action}") |> render_click()
    view |> form("#confirm-action", action: form) |> render_submit()
  end

  test "an operator pauses and unpauses a run from its page" do
    run = waiting("Controls pause #{System.unique_integer([:positive])}")
    {:ok, view, _} = live(build_conn(), "/loom/runs/#{run.workflow_id}?step=draft")

    html = act(view, :pause, %{reason: "looks stuck"})
    assert html =~ "Pause requested"
    assert get(run.workflow_id).status == :paused
    assert %{reason: "looks stuck"} = get(run.workflow_id).pause

    html = render(view)
    assert html =~ "run-paused" and html =~ "looks stuck"

    html = act(view, :unpause, %{reason: "fine"})
    assert html =~ "Unpaused"
    assert get(run.workflow_id).status == :waiting_for_approval
  end

  test "a finished run is rewound from a step with a corrected input" do
    run = waiting("Controls rewind #{System.unique_integer([:positive])}")

    {:ok, _} =
      Loom.cancel(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        Loom.Workflow.cancellation(run, "end-#{run.workflow_id}", "done")
      )

    {:ok, _} =
      Loom.Testing.await_status(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        run.workflow_id,
        :cancelled
      )

    {:ok, view, _} = live(build_conn(), "/loom/runs/#{run.workflow_id}?step=draft")
    html = act(view, :rewind, %{input: ~s({"note": "fixed"})})
    assert [_, new] = Regex.run(~r/Rewound as a new run: (wf-[0-9a-f]+)/, html)

    assert %{rewound_from: %{workflow_id: id, step_id: "draft", corrected_inputs: ["draft"]}} =
             get(new)

    assert id == run.workflow_id

    # Malformed JSON is refused before anything is sent.
    {:ok, view, _} = live(build_conn(), "/loom/runs/#{run.workflow_id}?step=draft")
    assert act(view, :rewind, %{input: "{nope"}) =~ "valid JSON"
  end

  test "every run a search selects is paused in one reviewed batch" do
    title = "Controls batch #{System.unique_integer([:positive])}"
    runs = for _ <- 1..2, do: waiting(title)
    {:ok, view, _} = live(build_conn(), "/loom?" <> URI.encode_query(%{"q" => title}))

    html = view |> element("#search-bulk-pause") |> render_click()
    assert html =~ "2 runs match"

    html =
      view
      |> form("#search-bulk-confirm", search_bulk: %{reason: "maintenance"})
      |> render_submit()

    assert html =~ "2 accepted"
    for run <- runs, do: assert(get(run.workflow_id).status == :paused)
  end
end
