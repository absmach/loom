# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHostTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  defp submit(title, mode \\ "wait", delay \\ 0) do
    {:ok, %{workflow_id: id}} = DashboardHost.Demo.submit(title, mode, delay)
    id
  end

  defp ready(id),
    do:
      Loom.Testing.await_status(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        id,
        :waiting_for_approval
      )

  defp path(id), do: "/loom/runs/" <> id

  test "instance telemetry survives filters and reconnect and clears on revocation" do
    {:ok, view, _} =
      live(build_conn(), "/loom/execution?resource_tab=capacity&q=nonexistent-telemetry-fixture")

    assert has_element?(view, "#execution-cohort-total strong", "0")
    assert has_element?(view, "#api-telemetry", "Entire instance")
    assert has_element?(view, "[data-api='query.aggregate']")
    assert has_element?(view, "#telemetry-freshness", "do not apply")
    send(view.pid, :refresh)
    {:ok, reopened, _} = live(build_conn(), "/loom/execution?resource_tab=capacity")
    assert has_element?(reopened, "#api-telemetry-table")
    Application.put_env(:dashboard_host, :allow_telemetry, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_telemetry) end)
    send(reopened.pid, :refresh)
    eventually(fn -> has_element?(reopened, "#telemetry-status", "not shared") end)
    refute has_element?(reopened, "#api-telemetry-table")
    assert has_element?(reopened, "#execution-cohort-total")
    Application.put_env(:dashboard_host, :allow_telemetry, true)
    Application.put_env(:dashboard_host, :allow_reads, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_reads) end)
    send(view.pid, :refresh)
    eventually(fn -> has_element?(view, "#execution-cohort-error") end)
    assert has_element?(view, "#api-telemetry")
  end

  test "execution cohort survives refresh and reconnect and clears revoked limits" do
    id = submit("Executor visibility cohort")
    {:ok, _} = ready(id)
    url = "/loom/execution?resource_tab=capacity&q=Executor+visibility+cohort"
    {:ok, view, _} = live(build_conn(), url)
    assert has_element?(view, "#execution-capacity", "Selected cohort")
    assert has_element?(view, "#executor-operations", "fixture.draft")
    assert has_element?(view, "#executor-gates strong", "1")
    assert has_element?(view, "#reservations-held strong", "0")
    assert has_element?(view, "#reservations-released strong", "2")
    assert has_element?(view, "#reservations-limit strong", "Unlimited")
    render_patch(view, "/loom?view=usage&q=Executor+visibility+cohort")
    assert has_element?(view, "#cohort-usage", "All pages · selected creation cohort")

    if System.get_env("LOOM_BUDGET_MICROUNITS") do
      assert has_element?(view, "#usage-verified strong", "0")
      assert has_element?(view, "#usage-total strong", "0")
      assert has_element?(view, "#usage-coverage", "2 verified")
    else
      assert has_element?(view, "#usage-total strong", "—")
      assert has_element?(view, "#usage-coverage", "2 without accounting")
    end

    view |> element("#usage-runs-back") |> render_click()
    open_view(view, "execution")
    Application.put_env(:dashboard_host, :allow_capacity, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_capacity) end)
    send(view.pid, :refresh)
    eventually(fn -> has_element?(view, "#executor-limit", "Not shared by host policy") end)
    assert has_element?(view, "#executor-limit strong", "—")
    assert has_element?(view, "#reservations-limit strong", "—")
    {:ok, reconnected, _} = live(build_conn(), url)
    assert has_element?(reconnected, "#executor-limit strong", "—")
    assert has_element?(reconnected, "#executor-gates strong", "1")
    render_patch(reconnected, "/loom?view=usage&q=Executor+visibility+cohort")
    assert has_element?(reconnected, "#usage-coverage", "2 stored attempts")
    Application.put_env(:dashboard_host, :allow_reads, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_reads) end)
    send(reconnected.pid, :refresh)
    eventually(fn -> has_element?(reconnected, ".loom-error") end)
    refute has_element?(reconnected, "#execution-capacity")
    refute has_element?(reconnected, "#cohort-usage")
  end

  test "executor inventory ignores workflow filters and clears revoked observations on refresh" do
    {:ok, view, _} =
      live(
        build_conn(),
        "/loom/execution?resource_tab=workers&q=no-such-workflow&from=2000-01-01T00:00:00&to=2000-01-02T00:00:00"
      )

    refute has_element?(view, "#execution-capacity")
    assert has_element?(view, "[data-executor='demo-healthy'] .health-healthy", "Healthy")
    assert has_element?(view, "[data-executor='demo-stale'] .health-unknown", "Unknown")
    assert has_element?(view, "[data-executor='demo-stale']", "Last report: Healthy")
    assert has_element?(view, "[data-executor='demo-unknown']", "—")
    Application.put_env(:dashboard_host, :allow_executors, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_executors) end)
    send(view.pid, :refresh)
    eventually(fn -> has_element?(view, "#executor-inventory-status", "not shared") end)
    refute has_element?(view, "#executor-inventory-table")
    assert has_element?(view, "#execution-nav[aria-current='page']")
    refute has_element?(view, "#execution-tabs")
    {:ok, reconnected, _} = live(build_conn(), "/loom/execution?resource_tab=workers")
    assert has_element?(reconnected, "#executor-inventory-status", "not shared")
    Application.put_env(:dashboard_host, :allow_executors, true)
    send(reconnected.pid, :refresh)
    eventually(fn -> has_element?(reconnected, "#executor-inventory-table") end)
    Application.put_env(:dashboard_host, :allow_reads, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_reads) end)
    send(reconnected.pid, :refresh)
    render(reconnected)
    assert has_element?(reconnected, "#executor-inventory-table")
  end

  test "finish-time panel refreshes terminal outcomes and clears on read revocation" do
    id = submit("Finish panel coverage")
    {:ok, snapshot} = ready(id)
    # Explicit future boundary keeps this bookmark fixed while the run finishes.
    before =
      DateTime.utc_now()
      |> DateTime.add(60, :second)
      |> DateTime.to_naive()
      |> NaiveDateTime.to_iso8601()

    url =
      "/loom?" <>
        URI.encode_query(%{"view" => "metrics", "q" => "Finish panel coverage", "to" => before})

    {:ok, view, _} = live(build_conn(), url)
    assert has_element?(view, "#history-total strong", "0")
    assert has_element?(view, "#history-duration strong", "—")

    {:ok, _} =
      Loom.cancel(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        Loom.Workflow.cancellation(snapshot, "finish-panel", "done")
      )

    {:ok, _} =
      Loom.Testing.await_status(DashboardHost.Loom, DashboardHost.Demo.context(), id, :cancelled)

    send(view.pid, :refresh)
    eventually(fn -> has_element?(view, "#history-total strong", "1") end)
    assert has_element?(view, "#history-duration", "1 known · 0 unknown")
    assert has_element?(view, "#history-range", "including runs created earlier")
    assert length(:sys.get_state(view.pid).socket.assigns.history.buckets) == 24
    {:ok, reconnected, _} = live(build_conn(), url)
    assert has_element?(reconnected, "#history-total strong", "1")
    Application.put_env(:dashboard_host, :allow_reads, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_reads) end)
    send(reconnected.pid, :refresh)
    eventually(fn -> has_element?(reconnected, ".loom-error") end)
    refute has_element?(reconnected, "#finish-history")
  end

  @tag :retention
  test "expired history remains inspectable and cursor recovery preserves approval controls" do
    id = submit("Retained history")
    {:ok, snapshot} = ready(id)
    assert snapshot.event_history.truncated
    {:ok, view, _} = live(build_conn(), path(id))
    assert has_element?(view, "#event-retention-notice", "Earlier events have expired")
    assert has_element?(view, "#action-approve")
    assert has_element?(view, "#event-#{snapshot.event_history.first_available_sequence}")
    render_patch(view, path(id) <> "?event_after=999999")
    assert has_element?(view, "#event-cursor-notice", "ahead of stored history")
    assert has_element?(view, "#event-retention-notice")
    assert has_element?(view, "#action-approve")

    # Exercise recovery after a paused subscriber falls behind pruning.
    state = :sys.get_state(view.pid)
    sub = state.socket.assigns.subscription
    GenServer.stop(sub)
    send(view.pid, {:loom_subscription_error, sub, %{code: :cursor_expired}})

    eventually(fn ->
      has_element?(view, "#action-approve") and
        :sys.get_state(view.pid).socket.assigns.subscription != sub
    end)

    view |> element("#action-approve") |> render_click()
    view |> form("#confirm-action") |> render_submit()

    eventually(fn ->
      send(view.pid, :refresh)

      case Loom.get(DashboardHost.Loom, DashboardHost.Demo.context(), id) do
        {:ok, %{status: :completed}} -> true
        _ -> false
      end
    end)

    {:ok, reconnected, _} = live(build_conn(), path(id))
    assert has_element?(reconnected, "#event-retention-notice")
    refute has_element?(reconnected, "#action-approve")
  end

  @tag :budget
  test "usage checks settle budget without changing an accepted draft or its gate" do
    id = submit("Usage receipt", "usage_late")
    {:ok, before} = ready(id)
    [attempt] = hd(before.steps).attempts
    assert attempt.budget.status == :reserved
    assert attempt.budget.usage_microunits == :null
    {:ok, view, _} = live(build_conn(), path(id) <> "?step=draft")
    assert has_element?(view, "#operation-budget", "Unknown")
    assert has_element?(view, "#action-reconcile", "Check usage")
    view |> element("#action-reconcile") |> render_click()
    assert has_element?(view, "#action-confirmation-title", "Check usage")
    view |> form("#confirm-action") |> render_submit()

    eventually(fn ->
      send(view.pid, :refresh)
      has_element?(view, "#operation-budget", "7 microunits")
    end)

    {:ok, after_check} = ready(id)
    assert hd(after_check.steps).output == hd(before.steps).output
    assert hd(after_check.steps).attempt_count == 1
    assert hd(hd(after_check.steps).attempts).budget.status == :settled
    assert List.last(after_check.steps).gate == List.last(before.steps).gate
    {:ok, reconnected, _} = live(build_conn(), path(id) <> "?step=draft")
    assert has_element?(reconnected, "#operation-budget", "7 microunits")
    refute has_element?(reconnected, "#action-reconcile")
  end

  test "remote submission keeps the handle private and inspects asynchronous work" do
    id = submit("Remote job", "remote")
    context = DashboardHost.Demo.context()
    {:ok, snapshot} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :suspended)
    [attempt] = hd(snapshot.steps).attempts
    assert attempt.submission.status == :acknowledged
    assert attempt.submission.handle_available
    {:ok, view, html} = live(build_conn(), path(id) <> "?step=draft")
    assert has_element?(view, "#remote-submission", "host acknowledged")
    assert has_element?(view, "#operation-capacity", "One operation reservation is held")
    refute html =~ "remote_ref"
    refute html =~ "receipt_ref"
    {:ok, cohort, _} = live(build_conn(), "/loom/execution?resource_tab=capacity&q=Remote+job")
    assert has_element?(cohort, "#executor-active strong", "0")
    assert has_element?(cohort, "#reservations-held strong", "1")
    assert has_element?(cohort, "#reservation-freshness", "1 uncertain")
    Process.sleep(350)
    view |> element("#action-reconcile") |> render_click()
    view |> form("#confirm-action") |> render_submit()

    eventually(fn ->
      send(view.pid, :refresh)
      has_element?(view, "#attempt-evidence", "Remote draft")
    end)

    {:ok, current} = Loom.get(DashboardHost.Loom, context, id)
    assert current.status == :suspended
    assert hd(current.steps).attempt_count == 1
    assert hd(current.steps).status == :completed
    {:ok, reconnected, _} = live(build_conn(), path(id) <> "?step=draft")
    assert has_element?(reconnected, "#remote-submission", "host acknowledged")
    assert has_element?(reconnected, "#operation-capacity", "reservation was released")
    send(cohort.pid, :refresh)
    eventually(fn -> has_element?(cohort, "#reservations-held strong", "0") end)
    assert has_element?(cohort, "#reservations-released strong", "1")
  end

  test "a lost remote acknowledgement is recovered without another submission" do
    id = submit("Lost remote acknowledgement", "remote_lost")
    context = DashboardHost.Demo.context()
    {:ok, snapshot} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :suspended)
    assert hd(hd(snapshot.steps).attempts).submission.status == :unconfirmed
    {:ok, view, _} = live(build_conn(), path(id) <> "?step=draft")
    assert has_element?(view, "#remote-submission", "No confirmed submission response")
    Process.sleep(350)
    view |> element("#action-reconcile") |> render_click()
    view |> form("#confirm-action") |> render_submit()

    eventually(fn ->
      send(view.pid, :refresh)
      has_element?(view, "#remote-submission", "recovered the work reference")
    end)

    assert has_element?(view, "#attempt-evidence", "Remote draft")
    {:ok, current} = Loom.get(DashboardHost.Loom, context, id)
    assert current.status == :suspended
    assert hd(current.steps).attempt_count == 1
  end

  test "external cancellation binds the attempt and keeps the run suspended" do
    id = submit("External job", "external")
    context = DashboardHost.Demo.context()
    {:ok, snapshot} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :suspended)
    attempt = hd(hd(snapshot.steps).attempts)
    {:ok, view, _} = live(build_conn(), path(id) <> "?step=draft")
    assert has_element?(view, "#action-cancel_effect", "Stop external work")

    render_click(view, "begin_action", %{
      "action" => "cancel_effect",
      "revision" => to_string(snapshot.revision),
      "step" => "draft",
      "attempt" => "forged"
    })

    refute has_element?(view, "#action-confirmation")
    view |> element("#action-cancel_effect") |> render_click()
    assert has_element?(view, "#action-confirmation", attempt.attempt_id)
    assert has_element?(view, "#action-confirmation", "It may already have completed")
    view |> form("#confirm-action") |> render_submit()

    eventually(fn ->
      send(view.pid, :refresh)
      has_element?(view, "#attempt-reconciliation", "Cancelled")
    end)

    assert has_element?(view, "#attempt-reconciliation", "External cancellation requested")
    refute has_element?(view, "#action-cancel_effect")
    {:ok, after_stop} = Loom.get(DashboardHost.Loom, context, id)
    assert after_stop.status == :suspended
    assert hd(after_stop.steps).status == :cancelled
    assert hd(after_stop.steps).attempt_count == 1
    assert length(action_events(id, "operation_cancellation_requested")) == 1
    {:ok, reconnected, _} = live(build_conn(), path(id) <> "?step=draft")
    assert has_element?(reconnected, "#attempt-reconciliation", "Cancelled")
    assert has_element?(reconnected, "#attempt-reconciliation", "External cancellation requested")
  end

  test "external cancellation cannot overwrite an already completed host effect" do
    id = submit("Completion won", "uncertain")

    {:ok, _} =
      Loom.Testing.await_status(DashboardHost.Loom, DashboardHost.Demo.context(), id, :suspended)

    {:ok, view, _} = live(build_conn(), path(id) <> "?step=draft")
    view |> element("#action-cancel_effect") |> render_click()
    view |> form("#confirm-action") |> render_submit()

    eventually(fn ->
      send(view.pid, :refresh)
      has_element?(view, "#attempt-reconciliation", "Completed")
    end)

    assert has_element?(view, "#attempt-evidence", "Recovered draft")
    refute has_element?(view, "#action-cancel_effect")
  end

  test "external cancellation rechecks host and native authority" do
    id = submit("Protected external job", "external")

    {:ok, _} =
      Loom.Testing.await_status(DashboardHost.Loom, DashboardHost.Demo.context(), id, :suspended)

    on_exit(fn ->
      Application.delete_env(:dashboard_host, :allow_actions)
      Application.delete_env(:dashboard_host, :allow_native_actions)
    end)

    Application.put_env(:dashboard_host, :allow_actions, false)
    {:ok, view, _} = live(build_conn(), path(id) <> "?step=draft")
    refute has_element?(view, "#action-cancel_effect")
    Application.put_env(:dashboard_host, :allow_actions, true)
    send(view.pid, :refresh)
    render(view)
    view |> element("#action-cancel_effect") |> render_click()
    Application.put_env(:dashboard_host, :allow_actions, false)
    view |> form("#confirm-action") |> render_submit()
    assert has_element?(view, "#action-notice", "not authorized")
    assert action_events(id, "operation_cancellation_requested") == []
    Application.put_env(:dashboard_host, :allow_actions, true)
    send(view.pid, :refresh)
    render(view)
    view |> element("#action-cancel_effect") |> render_click()
    Application.put_env(:dashboard_host, :allow_native_actions, false)
    view |> form("#confirm-action") |> render_submit()
    assert has_element?(view, "#action-notice", "not authorized")
    assert action_events(id, "operation_cancellation_requested") == []
  end

  test "an outcome check records host evidence without resuming the run" do
    id = submit("Lost response", "uncertain")
    context = DashboardHost.Demo.context()
    {:ok, snapshot} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :suspended)
    attempt = hd(hd(snapshot.steps).attempts)
    {:ok, view, _} = live(build_conn(), path(id) <> "?step=draft")
    assert has_element?(view, "#attempt-reconciliation", "No outcome check")
    assert has_element?(view, "#action-reconcile", "Check outcome")

    render_click(view, "begin_action", %{
      "action" => "reconcile",
      "revision" => to_string(snapshot.revision),
      "step" => "draft",
      "attempt" => "forged"
    })

    refute has_element?(view, "#action-confirmation")

    view |> element("#action-reconcile") |> render_click()
    assert has_element?(view, "#action-confirmation", attempt.attempt_id)
    assert has_element?(view, "#action-confirmation", "without restarting work")
    view |> form("#confirm-action") |> render_submit()

    eventually(fn ->
      send(view.pid, :refresh)
      has_element?(view, "#attempt-reconciliation", "observation has been recorded")
    end)

    assert has_element?(view, "#attempt-reconciliation", "Completed")
    assert has_element?(view, "#attempt-evidence", "Recovered draft")
    refute has_element?(view, "#action-reconcile")
    {:ok, after_check} = Loom.get(DashboardHost.Loom, context, id)
    assert after_check.status == :suspended
    assert hd(after_check.steps).attempt_count == 1
    assert hd(after_check.steps).status == :completed
    assert length(action_events(id, "operation_reconciled")) == 1
    {:ok, reconnected, _} = live(build_conn(), path(id) <> "?step=draft")
    assert has_element?(reconnected, "#attempt-reconciliation", "observation has been recorded")
  end

  test "explicit cancellation of a retry fixture does not itself authorize retry" do
    id = submit("Cancel retry fixture", "retryable")
    context = DashboardHost.Demo.context()
    {:ok, snapshot} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :suspended)
    attempt = hd(hd(snapshot.steps).attempts)

    command =
      Loom.Workflow.effect_cancellation(snapshot, "draft", attempt.attempt_id, "explicit-stop")

    assert {:ok, _} = Loom.cancel_effect(DashboardHost.Loom, context, command)

    eventually(fn ->
      {:ok, run} = Loom.get(DashboardHost.Loom, context, id)
      hd(run.steps).status == :cancelled
    end)

    {:ok, run} = Loom.get(DashboardHost.Loom, context, id)
    refute run.continuation.retry.eligible
    assert hd(hd(run.steps).attempts).reconciliation.outcome == :cancelled
  end

  test "repair policy explains repeated candidates, stalled progress and satisfied steps" do
    for {mode, text, expected} <- [
          {"repair_repeat", "candidate was already considered", :failed},
          {"repair_stalled", "progress evidence has not changed", :failed},
          {"repair_satisfied", "no further repair was needed", :waiting_for_approval}
        ] do
      id = submit("Repair policy #{mode}", mode)

      {:ok, run} =
        Loom.Testing.await_status(DashboardHost.Loom, DashboardHost.Demo.context(), id, expected)

      step = Enum.find(run.steps, &(&1.id == "repair-2"))
      assert step.attempt_count == 0
      {:ok, view, html} = live(build_conn(), path(id) <> "?step=repair-2")
      assert has_element?(view, "#repair-policy", text)
      assert has_element?(view, "#repair-policy", "Repair admissions")
      refute html =~ "receipt_ref"
      refute html =~ "fixture-grant"
      refute has_element?(view, "#action-retry")
      send(view.pid, :refresh)
      assert has_element?(view, "#repair-policy", text)
      {:ok, reloaded, _} = live(build_conn(), path(id) <> "?step=repair-2")
      assert has_element?(reloaded, "#repair-policy", text)
      reloaded |> element("#repair-policy a") |> render_click()
      assert_patch(reloaded, path(id) <> "?pane=inspector&step=assess-2&tab=output")
    end
  end

  test "delayed retry confirmation survives reload and cancels the exact schedule" do
    id = submit("Scheduled retry", "retryable")
    context = DashboardHost.Demo.context()
    {:ok, _} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :suspended)
    {:ok, view, _} = live(build_conn(), path(id) <> "?step=draft")
    refute has_element?(view, "#action-schedule_retry")
    view |> element("#action-reconcile") |> render_click()
    view |> form("#confirm-action") |> render_submit()

    eventually(fn ->
      send(view.pid, :refresh)
      has_element?(view, "#action-schedule_retry")
    end)

    view |> element("#action-schedule_retry") |> render_click()
    assert has_element?(view, "#action-confirmation", "Not before")
    assert has_element?(view, "#action-confirmation", "survives restart")
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_native_actions) end)
    Application.put_env(:dashboard_host, :allow_native_actions, false)
    view |> form("#confirm-action") |> render_submit()
    assert has_element?(view, "#action-notice", "not authorized")
    assert action_events(id, "workflow_retry_scheduled") == []
    Application.put_env(:dashboard_host, :allow_native_actions, true)
    view |> element("#action-schedule_retry") |> render_click()

    view
    |> form("#confirm-action")
    |> render_submit(%{"action" => %{"not_before_unix_ms" => "1"}})

    {:ok, pending} = Loom.get(DashboardHost.Loom, context, id)
    assert pending.continuation.retry_schedule.status == :scheduled

    assert pending.continuation.retry_schedule.not_before_unix_ms >
             System.system_time(:millisecond)

    assert hd(pending.steps).attempt_count == 1
    assert has_element?(view, "#retry-schedule", "Waiting until")
    refute has_element?(view, "#action-retry")
    refute has_element?(view, "#action-schedule_retry")
    {:ok, reloaded, html} = live(build_conn(), path(id) <> "?step=draft")
    assert has_element?(reloaded, "#retry-schedule", "Waiting until")
    refute html =~ "fixture-grant"
    refute html =~ "receipt_ref"
    reloaded |> element("#action-cancel_retry") |> render_click()

    assert has_element?(
             reloaded,
             "#action-confirmation",
             pending.continuation.retry_schedule.command_id
           )

    Application.put_env(:dashboard_host, :allow_native_actions, false)
    reloaded |> form("#confirm-action") |> render_submit()
    assert has_element?(reloaded, "#action-notice", "not authorized")
    Application.put_env(:dashboard_host, :allow_native_actions, true)
    reloaded |> element("#action-cancel_retry") |> render_click()
    reloaded |> form("#confirm-action") |> render_submit()
    assert has_element?(reloaded, "#retry-schedule", "Cancelled before activation")
    assert has_element?(reloaded, "#action-retry")
    refute has_element?(reloaded, "#action-cancel_retry")
    assert length(action_events(id, "workflow_retry_scheduled")) == 1
    assert length(action_events(id, "workflow_retry_schedule_cancelled")) == 1
    assert action_events(id, "workflow_retry_requested") == []
  end

  test "verified retry uses an exact confirmation and preserves both attempts" do
    id = submit("Retry after fenced work", "retryable")
    context = DashboardHost.Demo.context()
    {:ok, _} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :suspended)
    {:ok, view, _} = live(build_conn(), path(id) <> "?step=draft")
    refute has_element?(view, "#action-retry")
    view |> element("#action-reconcile") |> render_click()
    view |> form("#confirm-action") |> render_submit()

    eventually(fn ->
      send(view.pid, :refresh)
      has_element?(view, "#action-retry")
    end)

    {:ok, before_retry} = Loom.get(DashboardHost.Loom, context, id)
    original = hd(hd(before_retry.steps).attempts)
    view |> element("#action-retry") |> render_click()
    assert has_element?(view, "#action-confirmation", original.attempt_id)
    assert has_element?(view, "#action-confirmation", "own budget reservation")
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_native_actions) end)
    Application.put_env(:dashboard_host, :allow_native_actions, false)
    view |> form("#confirm-action") |> render_submit()
    assert has_element?(view, "#action-notice", "not authorized")
    assert action_events(id, "workflow_retry_requested") == []
    Application.put_env(:dashboard_host, :allow_native_actions, true)
    view |> element("#action-retry") |> render_click()
    view |> form("#confirm-action") |> render_submit()

    {:ok, after_retry} =
      Loom.Testing.await_status(DashboardHost.Loom, context, id, :waiting_for_approval)

    [old, new] = hd(after_retry.steps).attempts
    assert old.attempt_id == original.attempt_id
    assert old.status == :superseded
    assert old.reconciliation.outcome == :safely_retryable
    assert new.number == 2
    assert new.retry.previous_attempt_id == old.attempt_id
    assert after_retry.continuation.deadline_unix_ms == before_retry.continuation.deadline_unix_ms
    {:ok, reloaded, _} = live(build_conn(), path(id) <> "?step=draft&attempt=" <> new.attempt_id)
    assert has_element?(reloaded, "#attempt-evidence", "Retried draft")
    assert has_element?(reloaded, "#attempt-retry", old.attempt_id)
    assert length(action_events(id, "workflow_retry_requested")) == 1
    {:ok, old_view, _} = live(build_conn(), path(id) <> "?step=draft&attempt=" <> old.attempt_id)
    assert has_element?(old_view, "#attempt-retry", "superseded")
    refute has_element?(old_view, "#action-retry")
  end

  test "explicit continuation preserves recovered output and reaches the next approval" do
    id = submit("Resume recovered draft", "uncertain")
    context = DashboardHost.Demo.context()
    {:ok, before_check} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :suspended)
    attempt = hd(hd(before_check.steps).attempts)

    command =
      Loom.Workflow.reconciliation(
        before_check,
        "draft",
        attempt.attempt_id,
        "check-before-resume"
      )

    assert {:ok, _} = Loom.reconcile(DashboardHost.Loom, context, command)

    eventually(fn ->
      {:ok, run} = Loom.get(DashboardHost.Loom, context, id)
      run.continuation.eligible
    end)

    {:ok, before_resume} = Loom.get(DashboardHost.Loom, context, id)
    {:ok, view, _} = live(build_conn(), path(id) <> "?step=draft")
    view |> element("#action-resume") |> render_click()
    assert has_element?(view, "#action-confirmation", "original deadline")
    assert has_element?(view, "#action-confirmation", "Remaining steps")
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_native_actions) end)
    Application.put_env(:dashboard_host, :allow_native_actions, false)
    view |> form("#confirm-action") |> render_submit()
    assert has_element?(view, "#action-notice", "not authorized")
    assert action_events(id, "workflow_resume_requested") == []
    Application.put_env(:dashboard_host, :allow_native_actions, true)
    view |> element("#action-resume") |> render_click()
    view |> form("#confirm-action") |> render_submit()

    assert {:ok, after_resume} =
             Loom.Testing.await_status(DashboardHost.Loom, context, id, :waiting_for_approval)

    assert hd(after_resume.steps) == hd(before_resume.steps)
    assert Enum.at(after_resume.steps, 1).attempt_count == 1

    assert after_resume.continuation.deadline_unix_ms ==
             before_resume.continuation.deadline_unix_ms

    assert after_resume.continuation.count == 1
    assert length(action_events(id, "workflow_resumed")) == 1
    {:ok, reconnected, _} = live(build_conn(), path(id) <> "?step=accept")
    assert has_element?(reconnected, "#action-approve")
    refute has_element?(reconnected, "#action-resume")
  end

  test "outcome checks enforce host and native permission at confirmation" do
    id = submit("Protected inspection", "uncertain")

    {:ok, _} =
      Loom.Testing.await_status(DashboardHost.Loom, DashboardHost.Demo.context(), id, :suspended)

    on_exit(fn ->
      Application.delete_env(:dashboard_host, :allow_actions)
      Application.delete_env(:dashboard_host, :allow_native_actions)
    end)

    Application.put_env(:dashboard_host, :allow_actions, false)
    {:ok, view, _} = live(build_conn(), path(id) <> "?step=draft")
    refute has_element?(view, "#action-reconcile")
    Application.put_env(:dashboard_host, :allow_actions, true)
    send(view.pid, :refresh)
    render(view)
    view |> element("#action-reconcile") |> render_click()
    Application.put_env(:dashboard_host, :allow_native_actions, false)
    view |> form("#confirm-action") |> render_submit()
    assert has_element?(view, "#action-notice", "not authorized")
    assert action_events(id, "operation_reconciliation_requested") == []
  end

  test "filtered pages are scoped, bookmarkable and handle empty or malformed input" do
    title = "FindMe-#{System.unique_integer([:positive])}"
    id = submit(title)
    {:ok, _} = ready(id)
    submit("Unrelated document")
    {:ok, view, html} = live(build_conn(), "/loom?q=#{title}&status=waiting_for_approval")
    assert html =~ title
    refute has_element?(view, "#runs-table", "Unrelated document")
    assert has_element?(view, "#run-#{id}")
    view |> form("#run-filters", filters: %{q: "none-xyz", status: "failed"}) |> render_change()
    patch = assert_patch(view)
    query = URI.decode_query(URI.parse(patch).query)
    assert query["q"] == "none-xyz"
    assert query["status"] == "failed"
    assert query["from"] && query["to"]
    assert has_element?(view, ".loom-empty", "No matching runs")
    {:ok, _, _} = live(build_conn(), "/loom?q[x]=bad&status=bogus&event_after[x]=bad")
  end

  test "cohort totals span pages and a fixed UTC range survives refresh and reconnect" do
    title = "Cohort-#{System.unique_integer([:positive])}"
    ids = for n <- 1..21, do: submit("#{title}-#{n}")
    Enum.each(ids, &ready/1)
    {:ok, view, _} = live(build_conn(), "/loom?q=#{title}")
    assert has_element?(view, "#aggregate-total strong", "21")
    open_view(view, "usage")
    assert_patch(view)
    assert has_element?(view, "#usage-coverage", "42 stored attempts")

    view
    |> element(
      if(has_element?(view, "#usage-runs-back"), do: "#usage-runs-back", else: "#runs-view-all")
    )
    |> render_click()

    assert_patch(view)
    assert has_element?(view, "#aggregate-waiting_for_approval strong", "21")
    rows = :sys.get_state(view.pid).socket.assigns.runs
    assert length(rows) == 20
    keys = Enum.map(rows, &{&1.created_at_unix_ms, &1.workflow_id})
    assert keys == Enum.sort(keys, :desc)
    original_range = Map.take(:sys.get_state(view.pid).socket.assigns.params, ["from", "to"])
    view |> element(".loom-pagination a", "Next page") |> render_click()
    bookmark = assert_patch(view)
    assert URI.decode_query(URI.parse(bookmark).query)["cursor"]
    assert Map.take(URI.decode_query(URI.parse(bookmark).query), ["from", "to"]) == original_range
    assert has_element?(view, "#aggregate-total strong", "21")
    assert length(:sys.get_state(view.pid).socket.assigns.runs) == 1
    send(view.pid, :refresh)
    assert has_element?(view, "#aggregate-total strong", "21")
    {:ok, reopened, _} = live(build_conn(), bookmark)
    assert has_element?(reopened, "#aggregate-total strong", "21")
    bad_cursor = URI.decode_query(URI.parse(bookmark).query) |> Map.put("cursor", "invalid")
    render_patch(reopened, "/loom?" <> URI.encode_query(bad_cursor))
    assert has_element?(reopened, "#cohort-error", "cursor")
    refute has_element?(reopened, "#aggregate-total")
    reopened |> element(".loom-pagination a", "First page") |> render_click()
    assert has_element?(reopened, "#aggregate-total strong", "21")

    reopened
    |> form("#run-range", range: %{from: "2000-01-01T00:00", to: "2000-01-02T00:00"})
    |> render_submit()

    assert has_element?(reopened, "#aggregate-total strong", "0")
    assert has_element?(reopened, ".loom-empty")
    reopened |> element("#runs-view-metrics") |> render_click()
    assert has_element?(reopened, "#aggregate-duration", "0 known · 0 unknown")
    Application.put_env(:dashboard_host, :allow_reads, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_reads) end)
    send(view.pid, :refresh)
    assert has_element?(view, "[role='alert']")
    refute has_element?(view, "#run-aggregate")
  end

  test "malformed and reversed time ranges never broaden a query" do
    {:ok, view, _} = live(build_conn(), "/loom")
    render_submit(view, "filter_range", %{"range" => "malformed"})
    assert has_element?(view, "#run-aggregate")

    for query <- ["from[bad]=x", "from=nope", "from=2026-01-02T00:00:00&to=2026-01-01T00:00:00"] do
      {:ok, view, _} = live(build_conn(), "/loom?" <> query)
      assert has_element?(view, "[role='alert']", "valid UTC creation range")
      refute has_element?(view, "#run-aggregate")
      assert has_element?(view, "#run-range")
    end
  end

  test "graph step selection, attempts, candidate evidence and event pagination" do
    id = submit("Inspect this run")
    {:ok, _} = ready(id)
    {:ok, view, _} = live(build_conn(), path(id))
    assert has_element?(view, "#workflow-graph [data-step='accept'][aria-current='step']")
    assert has_element?(view, "#step-inspector", "Approval gate")
    assert has_element?(view, "#run-decisions", "Evidence fingerprint")
    view |> element("[data-step='draft']") |> render_click()
    assert_patch(view, path(id) <> "?pane=inspector&step=draft&tab=execution")
    assert has_element?(view, "#step-inspector", "Attempt 1")
    assert has_element?(view, "#step-inspector", "draft-v1")
    assert has_element?(view, "#event-history #event-1")
    # Complete from the host, then inspect a page after the initial events.
    {:ok, snapshot} = ready(id)

    {:ok, decision} =
      Loom.Workflow.decision(snapshot, "accept", "approve", :approve, "fixture-receipt")

    decision = %{
      decision
      | receipt_ref: DashboardHost.Policy.receipt(DashboardHost.Demo.context(), decision)
    }

    {:ok, _} = Loom.decide_gate(DashboardHost.Loom, DashboardHost.Demo.context(), decision)

    {:ok, _} =
      Loom.Testing.await_status(DashboardHost.Loom, DashboardHost.Demo.context(), id, :completed)

    render_patch(view, path(id) <> "?event_after=10&step=draft")
    refute has_element?(view, "#event-1")
    assert has_element?(view, "#event-history", "Completed")
  end

  test "closing a LiveView stops its subscription and leaves the workflow alive; reconnect catches up" do
    id = submit("Survives disconnect", "wait", 250)
    {:ok, view, _} = live(build_conn(), path(id))
    GenServer.stop(view.pid, :normal)
    {:ok, _} = ready(id)
    {:ok, reconnected, _} = live(build_conn(), path(id))
    assert has_element?(reconnected, "#step-inspector", "Approval gate")
    assert has_element?(reconnected, "#event-history #event-1")
  end

  test "attempt evidence is bookmarkable, survives refresh and rejects a foreign step attempt" do
    id = submit("Attempt evidence")
    {:ok, %{steps: [draft, review | _]}} = ready(id)
    [attempt] = draft.attempts
    [other] = review.attempts
    {:ok, view, _} = live(build_conn(), path(id) <> "?step=draft")
    assert has_element?(view, "#attempt-evidence", "fixture.draft")
    assert has_element?(view, ".loom-evidence-input", "Attempt evidence")
    assert has_element?(view, "#captured-logs", "No captured logs for this attempt")
    view |> element(".loom-attempt-link") |> render_click()

    assert_patch(
      view,
      path(id) <> "?attempt=#{attempt.attempt_id}&pane=inspector&step=draft&tab=execution"
    )

    view |> form("#log-filters", logs: %{q: "missing"}) |> render_change()

    bookmark =
      path(id) <>
        "?attempt=#{attempt.attempt_id}&log_q=missing&pane=inspector&step=draft&tab=execution"

    assert_patch(view, bookmark)
    send(view.pid, :refresh)
    assert has_element?(view, "#log-filters input[value='missing']")
    GenServer.stop(view.pid, :normal)
    {:ok, reconnected, _} = live(build_conn(), bookmark)
    assert has_element?(reconnected, "#attempt-evidence", attempt.attempt_id)
    assert has_element?(reconnected, "#log-filters input[value='missing']")
    render_patch(reconnected, path(id) <> "?attempt=#{other.attempt_id}&step=draft")
    assert has_element?(reconnected, "#execution-evidence", "unavailable for the selected step")
    refute has_element?(reconnected, "#attempt-evidence")
    render_patch(reconnected, path(id) <> "?step=draft&attempt[x]=bad&log_q[x]=bad")
    refute has_element?(reconnected, "#attempt-evidence")
    assert has_element?(reconnected, "#execution-evidence", "unavailable for the selected step")
    Application.put_env(:dashboard_host, :allow_reads, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_reads) end)
    send(reconnected.pid, :refresh)
    refute render(reconnected) =~ "Attempt evidence"
    refute has_element?(reconnected, "#attempt-evidence")
  end

  test "revocation removes rendered data and a forged actor or tenant URL does not change scope" do
    title = "Private-title-#{System.unique_integer([:positive])}"
    id = submit(title)
    {:ok, _} = ready(id)
    {:ok, view, _} = live(build_conn(), path(id) <> "?tenant=other&actor=admin")
    assert render(view) =~ title
    Application.put_env(:dashboard_host, :allow_reads, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_reads) end)
    send(view.pid, :refresh)
    html = render(view)
    assert html =~ "access has expired"
    refute html =~ title
    refute html =~ "draft-v1"
    assert has_element?(view, "[role='alert']")
    refute has_element?(view, "#workflow-graph")
  end

  test "mount rechecks host session and missing runs reveal no data" do
    conn = build_conn() |> init_test_session(%{"demo_user" => "intruder"})
    {:ok, denied, _} = live(conn, "/loom")
    assert has_element?(denied, "[role='alert']", "not authorized")
    {:ok, missing, _} = live(build_conn(), "/loom/runs/unknown")
    assert has_element?(missing, "[role='alert']", "current scope")
  end

  test "compiled package assets are served by the host and contain no global reset" do
    css = get(build_conn(), "/loom-assets/v1/dashboard.css") |> response(200)
    assert css =~ ".loom-dashboard"
    refute css =~ "html{"
    js = get(build_conn(), "/assets/app.js") |> response(200)
    assert js =~ "LoomGraph"

    assert get(build_conn(), "/loom-assets/v1/hooks.js") |> response(200) =~
             "export const LoomGraph"
  end

  test "results are escaped and a failed operation exposes a bounded reason" do
    title = "<script>alert('test')</script>"
    id = submit(title, "fail")

    {:ok, _} =
      Loom.Testing.await_status(DashboardHost.Loom, DashboardHost.Demo.context(), id, :failed)

    {:ok, view, html} = live(build_conn(), path(id) <> "?step=draft")
    refute html =~ "<script>alert"
    assert has_element?(view, "#step-inspector", "missing a required section")
  end

  test "approve and reject use bound host receipts and record one native decision" do
    for {action, status} <- [{:approve, :completed}, {:reject, :rejected}] do
      id = submit("Decision #{action}")
      {:ok, before} = ready(id)
      {:ok, view, _} = live(build_conn(), path(id))
      view |> element("#action-#{action}") |> render_click()
      assert has_element?(view, "#action-confirmation", "Reviewed revision")
      # Browser values cannot replace the server's command, actor or decision.
      render_submit(view, "confirm_action", %{
        "workflow_id" => "other",
        "actor" => "admin",
        "decision" => "invented",
        "receipt_ref" => "forged"
      })

      assert has_element?(view, "#action-notice", "accepted")

      {:ok, _} =
        Loom.Testing.await_status(DashboardHost.Loom, DashboardHost.Demo.context(), id, status)

      render_submit(view, "confirm_action", %{})
      [event] = action_events(id, "workflow_gate_decided")
      assert event.data["actor_id"] == "demo-operator"
      assert event.data["decision"] == to_string(action)
      assert event.data["expected_revision"] == before.revision
      assert event.data["candidate_digest"] == List.last(before.steps).gate.candidate_digest
      assert byte_size(event.data["receipt_ref"]) == 64
      refute Map.has_key?(event.data, "authority_ref")
      render_patch(view, path(id) <> "?event_after=10")
      assert has_element?(view, ".loom-audit-details", "Decision record")
    end
  end

  test "cancellation requires a reason, ignores malformed form data and audits the reason" do
    id = submit("Cancel this run")
    {:ok, _} = ready(id)
    {:ok, view, _} = live(build_conn(), path(id))
    view |> element("#action-cancel") |> render_click()
    render_submit(view, "confirm_action", %{"action" => "malformed"})
    assert has_element?(view, "#action-notice", "cancellation reason")
    assert has_element?(view, "#action-confirmation")

    view
    |> form("#confirm-action", action: %{reason: "Superseded by the new request"})
    |> render_submit()

    assert has_element?(view, "#action-notice", "Cancellation requested")

    {:ok, _} =
      Loom.Testing.await_status(DashboardHost.Loom, DashboardHost.Demo.context(), id, :cancelled)

    [event] = action_events(id, "workflow_stopping")
    assert event.data["reason"] == "Superseded by the new request"
    assert event.data["actor_id"] == "demo-operator"
  end

  test "read access does not confer operator permissions and permission revocation is immediate" do
    id = submit("Read only")
    {:ok, snapshot} = ready(id)
    Application.put_env(:dashboard_host, :allow_actions, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_actions) end)
    {:ok, view, _} = live(build_conn(), path(id))
    refute has_element?(view, "#action-approve")

    render_click(view, "begin_action", %{
      "action" => "approve",
      "revision" => to_string(snapshot.revision),
      "step" => "accept"
    })

    refute has_element?(view, "#action-confirmation")
    assert has_element?(view, "#action-notice", "not authorized")
    Application.put_env(:dashboard_host, :allow_actions, true)
    send(view.pid, :refresh)
    render(view)
    view |> element("#action-approve") |> render_click()
    Application.put_env(:dashboard_host, :allow_actions, false)
    view |> form("#confirm-action") |> render_submit()
    assert has_element?(view, "#action-notice", "not authorized")
    assert action_events(id, "workflow_gate_decided") == []
  end

  test "native policy remains authoritative even when the UI offers actions" do
    id = submit("Native authority")
    {:ok, _} = ready(id)
    {:ok, view, _} = live(build_conn(), path(id))
    view |> element("#action-approve") |> render_click()
    Application.put_env(:dashboard_host, :allow_native_actions, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_native_actions) end)
    view |> form("#confirm-action") |> render_submit()
    assert has_element?(view, "#action-notice", "not authorized")
    assert action_events(id, "workflow_gate_decided") == []
  end

  test "receipt service failure cannot become approval" do
    id = submit("Receipt authority")
    {:ok, _} = ready(id)
    {:ok, view, _} = live(build_conn(), path(id))
    view |> element("#action-approve") |> render_click()
    Application.put_env(:dashboard_host, :receipt_failure, true)
    on_exit(fn -> Application.delete_env(:dashboard_host, :receipt_failure) end)
    view |> form("#confirm-action") |> render_submit()
    assert has_element?(view, "#action-notice", "not authorized")
    assert action_events(id, "workflow_gate_decided") == []
  end

  test "a confirmation cannot approve a run changed by another operator" do
    id = submit("Stale confirmation")
    {:ok, snapshot} = ready(id)
    {:ok, view, _} = live(build_conn(), path(id))
    view |> element("#action-approve") |> render_click()
    command = Loom.Workflow.cancellation(snapshot, "other-operator", "Already stopped")
    {:ok, _} = Loom.cancel(DashboardHost.Loom, DashboardHost.Demo.context(), command)

    {:ok, _} =
      Loom.Testing.await_status(DashboardHost.Loom, DashboardHost.Demo.context(), id, :cancelled)

    render_submit(view, "confirm_action", %{})
    assert has_element?(view, "#action-notice", "run changed")
    refute has_element?(view, "#action-confirmation")
    assert action_events(id, "workflow_gate_decided") == []
  end

  defp action_events(id, type) do
    {:ok, %{events: events}} =
      Loom.events(DashboardHost.Loom, DashboardHost.Demo.context(), id, limit: 500)

    Enum.filter(events, &(&1.type == type))
  end

  test "a deterministic process streams redacted activity, pauses, catches up and reconnects" do
    id = submit("Streaming evidence", "stream")
    {:ok, view, _} = live(build_conn(), path(id) <> "?step=draft")

    eventually(fn ->
      send(view.pid, :refresh)
      has_element?(view, "#activity-1", "progress 00 [REDACTED]")
    end)

    view |> element("#toggle-activity") |> render_click()
    assert has_element?(view, "#toggle-activity", "Resume following")
    frozen = view |> element(".loom-activity-entries") |> render()
    frozen_summary = view |> element("#model-activity") |> render()
    {:ok, _} = ready(id)
    send(view.pid, :refresh)
    assert view |> element(".loom-activity-entries") |> render() == frozen
    assert view |> element("#model-activity") |> render() == frozen_summary
    view |> element("#toggle-activity") |> render_click()
    assert has_element?(view, "#activity-12", "progress 11 [REDACTED]")
    assert has_element?(view, "#model-activity", "Synthetic counts · no LLM")
    assert has_element?(view, "#model-activity", "Tool · Failed")
    assert has_element?(view, "#model-activity", "Reported models")
    assert has_element?(view, "#token-usage-reports", "Synthetic drafter · no LLM")
    assert has_element?(view, "#token-usage-reports", "Synthetic helper · no LLM")
    assert has_element?(view, "#token-usage-reports", "123")
    assert has_element?(view, "#attempt-token-report", "123")
    assert has_element?(view, "#workflow-token-usage [data-metric=input_tokens]", "123")

    assert has_element?(
             view,
             "#workflow-token-usage [data-metric=cache_creation_input_tokens]",
             "7"
           )

    assert has_element?(
             view,
             "#workflow-token-usage [data-metric=reasoning_output_tokens]",
             "Unknown"
           )

    summary = view |> element("#model-activity") |> render()
    refute render(view) =~ "fixture-secret"

    view
    |> form("#activity-filters", activity: %{q: "progress", level: "warning"})
    |> render_change()

    assert has_element?(view, "#activity-7", "progress 06")
    refute has_element?(view, "#activity-1")
    assert view |> element("#model-activity") |> render() == summary
    GenServer.stop(view.pid, :normal)
    {:ok, reconnected, _} = live(build_conn(), path(id) <> "?step=draft")
    for sequence <- 1..12, do: assert(has_element?(reconnected, "#activity-#{sequence}"))
    assert reconnected |> element("#model-activity") |> render() == summary
    assert has_element?(reconnected, "#attempt-token-report", "123")
    # Twelve progress logs plus seven model/tool span observations.
    assert length(Regex.scan(~r/\sid="activity-\d+"/, render(reconnected))) == 19
    render_patch(reconnected, path(id) <> "?step=review")
    assert has_element?(reconnected, "#token-usage-unknown")
    assert has_element?(reconnected, "#attempt-token-report", "not applicable")
    refute has_element?(reconnected, "#model-activity", "Synthetic counts")
    render_patch(reconnected, path(id) <> "?step=draft")
    assert reconnected |> element("#model-activity") |> render() == summary
    {:ok, paused, _} = live(build_conn(), path(id) <> "?activity_paused=1&step=draft")
    assert has_element?(paused, "#toggle-activity", "Resume following")
    assert has_element?(paused, "#activity-12")
    GenServer.stop(paused.pid, :normal)
    render_click(reconnected, "filter_activity", %{"activity" => "invalid"})
    Application.put_env(:dashboard_host, :allow_reads, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_reads) end)
    send(reconnected.pid, :refresh)
    refute render(reconnected) =~ "progress 00"
    refute has_element?(reconnected, "#live-activity")
    refute has_element?(reconnected, "#model-activity")
    refute has_element?(reconnected, "#workflow-token-usage")
  end

  test "forged activity filters on a gate do not crash the view" do
    id = submit("Gate activity")
    {:ok, _} = ready(id)
    {:ok, view, _} = live(build_conn(), path(id))
    render_click(view, "filter_activity", %{"activity" => %{"q" => "forged"}})
    assert has_element?(view, "#step-inspector", "Approval gate")
  end

  test "the UI retains a bounded activity window and reports the retention gap" do
    id = submit("Burst evidence", "burst")
    {:ok, _} = ready(id)
    {:ok, view, _} = live(build_conn(), path(id) <> "?step=draft")
    assert has_element?(view, "#live-activity", "no longer retained")
    assert has_element?(view, "#model-activity", "window is incomplete")
    assert has_element?(view, "#activity-17", "burst 17")
    assert has_element?(view, "#activity-80", "burst 80")
    refute has_element?(view, "#activity-1")
    assert length(Regex.scan(~r/\sid="activity-\d+"/, render(view))) == 64

    for _ <- 1..3 do
      send(view.pid, :refresh)
      assert length(Regex.scan(~r/\sid="activity-\d+"/, render(view))) == 64
    end

    view |> form("#activity-filters", activity: %{q: "missing", level: ""}) |> render_change()
    assert has_element?(view, "#live-activity", "No matching records in this window")
  end

  defp eventually(fun, remaining \\ 200)
  defp eventually(_, 0), do: flunk("activity did not arrive")

  defp eventually(fun, remaining) do
    unless fun.() do
      Process.sleep(20)
      eventually(fun, remaining - 1)
    end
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
