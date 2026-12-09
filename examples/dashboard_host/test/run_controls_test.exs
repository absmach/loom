# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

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

  test "a step stuck at a wait is completed with an output from its page" do
    d =
      Loom.Workflow.new("Controls resolve #{System.unique_integer([:positive])}",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 4,
          max_attempts: 1,
          max_duration_ms: 600_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.wait("hold", "never", 600_000)

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        Loom.Workflow.submission(
          d,
          "resolve-#{System.unique_integer([:positive])}",
          "resolve",
          %{}
        )
      )

    Enum.find_value(1..200, fn _ ->
      hd(get(id).steps).status == :waiting_signal || (Process.sleep(25) && nil)
    end)

    {:ok, view, _} = live(build_conn(), "/loom/runs/#{id}?step=hold")

    html =
      act(view, :resolve_step, %{
        outcome: "completed",
        output: ~s({"by": "phone"}),
        reason: "approved by phone"
      })

    assert html =~ "Step resolved"

    {:ok, done} =
      Loom.Testing.await_status(DashboardHost.Loom, DashboardHost.Demo.context(), id, :completed)

    assert hd(done.steps).output == %{"by" => "phone"}
  end

  test "a long sleep is woken now from the run page" do
    d =
      Loom.Workflow.new("Controls wake #{System.unique_integer([:positive])}",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 4,
          max_attempts: 2,
          max_duration_ms: 600_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.sleep("nap", 500_000)

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        Loom.Workflow.submission(d, "wake-#{System.unique_integer([:positive])}", "wake", %{})
      )

    Enum.find_value(1..200, fn _ ->
      hd(get(id).steps).status == :sleeping || (Process.sleep(25) && nil)
    end)

    {:ok, view, _} = live(build_conn(), "/loom/runs/#{id}?step=nap")
    html = act(view, :reschedule_timer, %{delay_seconds: "0", reason: "skip the nap"})
    assert html =~ "Timer moved"

    {:ok, done} =
      Loom.Testing.await_status(DashboardHost.Loom, DashboardHost.Demo.context(), id, :completed)

    assert %{"woke_at_unix_ms" => _} = hd(done.steps).output
  end

  test "a finished run is scored from its page and lists the score" do
    d =
      Loom.Workflow.new("Controls score #{System.unique_integer([:positive])}",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 4,
          max_attempts: 2,
          max_duration_ms: 600_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.sleep("nap", 1)

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        Loom.Workflow.submission(d, "score-#{System.unique_integer([:positive])}", "score", %{})
      )

    {:ok, _} =
      Loom.Testing.await_status(DashboardHost.Loom, DashboardHost.Demo.context(), id, :completed)

    {:ok, view, _} = live(build_conn(), "/loom/runs/#{id}?step=nap")
    html = act(view, :score_run, %{name: "quality", value: "0.25", comment: "missed the point"})
    assert html =~ "Score recorded"
    assert [%{name: "quality", value: 0.25, comment: "missed the point"}] = get(id).scores
    assert render(view) =~ "missed the point"
  end

  test "a question an agent asked is answered from the run page" do
    d =
      Loom.Workflow.new("Controls ask #{System.unique_integer([:positive])}",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 4,
          max_attempts: 2,
          max_duration_ms: 600_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("agent", "fixture.ask", "1")

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        Loom.Workflow.submission(d, "ask-#{System.unique_integer([:positive])}", "ask", %{})
      )

    Enum.find_value(1..200, fn _ -> get(id).questions != [] || (Process.sleep(25) && nil) end)

    {:ok, _, html} = live(build_conn(), "/loom/runs/#{id}")
    assert html =~ "Waiting for an answer" and html =~ "Approve this refund of 120?"

    {:ok, view, _} = live(build_conn(), "/loom/runs/#{id}?step=agent")
    assert act(view, :answer, %{answer: ~s({"approved": "yes"})}) =~ "does not match"

    {:ok, view, _} = live(build_conn(), "/loom/runs/#{id}?step=agent")
    assert act(view, :answer, %{answer: ~s({"approved": true})}) =~ "Answer sent"

    {:ok, done} =
      Loom.Testing.await_status(DashboardHost.Loom, DashboardHost.Demo.context(), id, :completed)

    assert hd(done.steps).output == %{"answer" => %{"approved" => true}}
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
