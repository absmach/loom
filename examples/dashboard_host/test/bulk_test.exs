# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.BulkTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  defmodule BlockingHost do
    defdelegate resolve(session), to: DashboardHost.Access
    defdelegate navigation(session), to: DashboardHost.Access
    defdelegate resolve_target(session, target), to: DashboardHost.Access
    defdelegate actions(access, run), to: DashboardHost.Access
    defdelegate bulk_actions(access), to: DashboardHost.Access

    def authorize_action(action, access, command) do
      {owner, live} = Application.fetch_env!(:dashboard_host, :bulk_test_owner)

      if action in [:bulk_cancel, :bulk_retry] and self() != live do
        send(owner, {:bulk_worker, self(), command})

        # The test controls release; slow SQL/UI work must not unblock the fixture.
        ref = Process.monitor(owner)

        receive do
          :continue ->
            Process.demonitor(ref, [:flush])
            :ok

          {:DOWN, ^ref, :process, ^owner, _reason} ->
            exit(:test_owner_stopped)
        end
      end

      DashboardHost.Access.authorize_action(action, access, command)
    end
  end

  defmodule PartialPolicy do
    def authorize(action, context, resource, %{table: table}) do
      cond do
        action in [:bulk_cancel, :bulk_retry] and :ets.member(table, :deny_bulk) ->
          :deny

        action in [:cancel, :retry] and :ets.member(table, :pause_after_one) ->
          :ets.insert(table, {:deny_bulk, true})
          :allow

        action == :read and :ets.member(table, {:hide, resource.workflow_id}) ->
          :deny

        true ->
          DashboardHost.Policy.authorize(action, context, resource, %{})
      end
    end
  end

  defmodule CancellationOnlyHost do
    defdelegate resolve(session), to: DashboardHost.Access
    defdelegate navigation(session), to: DashboardHost.Access
    defdelegate resolve_target(session, target), to: DashboardHost.Access
    defdelegate actions(access, run), to: DashboardHost.Access
    defdelegate authorize_action(action, access, command), to: DashboardHost.Access
    def bulk_actions(_), do: [:cancel]
  end

  defmodule PartialHost do
    defdelegate navigation(session), to: DashboardHost.Access
    def resolve(session), do: resolve_target(session, "studio")

    def resolve_target(_, "studio"),
      do: {:ok, Application.fetch_env!(:dashboard_host, :bulk_test_access)}

    defdelegate bulk_actions(access), to: DashboardHost.Access
    defdelegate authorize_action(action, access, command), to: DashboardHost.Access

    def actions(access, run) do
      case run.status do
        :suspended ->
          DashboardHost.Access.actions(access, run)

        status when status in [:running, :waiting_for_approval] ->
          List.delete(DashboardHost.Access.actions(access, run), :retry)

        _ ->
          []
      end
    end
  end

  defmodule PartialCancellationOnlyHost do
    defdelegate resolve(session), to: PartialHost
    defdelegate navigation(session), to: PartialHost
    defdelegate resolve_target(session, target), to: PartialHost
    defdelegate actions(access, run), to: PartialHost
    defdelegate authorize_action(action, access, command), to: PartialHost
    def bulk_actions(_), do: [:cancel]
  end

  setup do
    on_exit(fn ->
      for key <- [
            :allow_actions,
            :allow_bulk,
            :allow_native_actions,
            :allow_reads,
            :bulk_test_owner,
            :bulk_test_access
          ] do
        Application.delete_env(:dashboard_host, key)
      end
    end)

    :ok
  end

  defp run(title) do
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

  defp open(title) do
    {:ok, view, _} = live(build_conn(), "/loom?" <> URI.encode_query(%{"q" => title}))
    view
  end

  defp select(view, run), do: view |> element("#bulk-select-#{run.workflow_id}") |> render_click()
  defp preview(view), do: view |> element("#bulk-preview") |> render_click()

  defp confirm(view, reason \\ "Reviewed batch"),
    do: view |> form("#bulk-confirm", bulk: %{reason: reason}) |> render_submit()

  defp state(view), do: :sys.get_state(view.pid).socket.assigns.bulk

  defp unchanged(run) do
    assert {:ok, %{revision: revision}} =
             Loom.get(DashboardHost.Loom, DashboardHost.Demo.context(), run.workflow_id)

    assert revision == run.revision
  end

  defp eventually(fun, n \\ 150)
  defp eventually(_, 0), do: flunk("bulk outcome did not arrive")

  defp eventually(fun, n) do
    if fun.(),
      do: :ok,
      else:
        (
          Process.sleep(20)
          eventually(fun, n - 1)
        )
  end

  test "retry receipt bookmarks show the typed operation without dispatching work" do
    {:ok, %{workflow_id: id}} = DashboardHost.Demo.submit("Bulk retry bookmark", "retryable")
    context = DashboardHost.Demo.context()
    {:ok, run} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :suspended)
    attempt = hd(hd(run.steps).attempts)

    {:ok, _} =
      Loom.reconcile(
        DashboardHost.Loom,
        context,
        Loom.Workflow.reconciliation(run, "draft", attempt.attempt_id, "retry-bookmark-inspect")
      )

    eventually(fn ->
      {:ok, current} = Loom.get(DashboardHost.Loom, context, id)
      current.continuation.retry.eligible
    end)

    {:ok, current} = Loom.get(DashboardHost.Loom, context, id)
    command = Loom.Workflow.bulk_retry([current], "sdk-retry-bookmark", "Reviewed safe retry")

    assert {:ok, %{counts: %{accepted: 1}}} =
             Loom.bulk_retry(DashboardHost.Loom, context, command)

    {:ok, _} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :waiting_for_approval)
    {:ok, before_events} = Loom.events(DashboardHost.Loom, context, id)
    {:ok, view, _} = live(build_conn(), "/loom?batch=sdk-retry-bookmark")
    assert has_element?(view, "#bulk-retry", "1 accepted")
    refute has_element?(view, "#bulk-continue")
    assert has_element?(view, "#bulk-receipt", "original attempt #{attempt.attempt_id}")
    assert state(view).command == command
    render_click(view, "bulk_operation", %{"operation" => "cancel"})
    assert state(view).operation == :retry
    render_click(view, "bulk_continue", %{})
    render_submit(view, "bulk_confirm", %{"bulk" => %{"reason" => "forged"}})
    send(view.pid, :refresh)
    assert has_element?(view, "#bulk-retry", "1 accepted")
    assert {:ok, ^before_events} = Loom.events(DashboardHost.Loom, context, id)
    assert {:ok, %{status: :waiting_for_approval}} = Loom.get(DashboardHost.Loom, context, id)
  end

  defp retryable(title, verify \\ true) do
    {:ok, %{workflow_id: id}} = DashboardHost.Demo.submit(title, "retryable")
    context = DashboardHost.Demo.context()
    {:ok, run} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :suspended)

    if verify do
      attempt = hd(hd(run.steps).attempts)

      {:ok, _} =
        Loom.reconcile(
          DashboardHost.Loom,
          context,
          Loom.Workflow.reconciliation(run, "draft", attempt.attempt_id, "inspect-" <> id)
        )

      eventually(fn ->
        {:ok, current} = Loom.get(DashboardHost.Loom, context, id)
        current.continuation.retry.eligible
      end)

      {:ok, current} = Loom.get(DashboardHost.Loom, context, id)
      current
    else
      run
    end
  end

  defp retry_mode(view), do: view |> element("#bulk-mode-retry") |> render_click()

  test "retry selection requires verified evidence and mode changes discard unconfirmed targets" do
    ready = retryable("Bulk candidate verified")
    unknown = retryable("Bulk candidate unknown", false)
    waiting = run("Bulk candidate waiting")
    scheduled = retryable("Bulk candidate scheduled")
    retry = scheduled.continuation.retry

    command =
      Loom.Workflow.schedule_retry(
        scheduled,
        retry.step_id,
        retry.attempt_id,
        "bulk-candidate-schedule",
        scheduled.deadline_unix_ms - 1000
      )

    assert {:ok, _} =
             Loom.schedule_retry(DashboardHost.Loom, DashboardHost.Demo.context(), command)

    view = open("Bulk candidate")
    select(view, waiting)
    retry_mode(view)
    assert state(view).selection == %{}
    assert has_element?(view, "#bulk-select-#{ready.workflow_id}")

    for r <- [unknown, waiting, scheduled] do
      refute has_element?(view, "#bulk-select-#{r.workflow_id}")

      render_click(view, "bulk_toggle", %{
        "id" => r.workflow_id,
        "revision" => to_string(r.revision)
      })

      assert state(view).selection == %{}
    end

    select(view, ready)
    preview(view)
    assert has_element?(view, "[data-bulk-target]", ready.continuation.retry.attempt_id)
    view |> element("#bulk-mode-cancel") |> render_click()
    assert state(view).selection == %{}
    assert state(view).command == nil
    unchanged(ready)
  end

  test "retry previews freeze original attempts across filters and reject changed revisions individually" do
    a = retryable("Bulk retry frozen A")
    b = retryable("Bulk retry frozen B")
    view = open("Bulk retry frozen")
    retry_mode(view)
    select(view, a)

    view
    |> form("#run-filters", filters: %{q: "Bulk retry frozen B", status: ""})
    |> render_change()

    assert_patch(view)
    select(view, b)
    preview(view)
    frozen = state(view).command

    assert frozen ==
             Loom.Workflow.bulk_retry(Map.values(state(view).selection), frozen.command_id, "")

    confirm(view, " ")
    assert has_element?(view, "#bulk-notice", "Enter a retry reason")

    {:ok, _} =
      Loom.retry(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        Loom.Workflow.retry(
          b,
          b.continuation.retry.step_id,
          b.continuation.retry.attempt_id,
          "bulk-external-retry"
        )
      )

    {:ok, _} =
      Loom.Testing.await_status(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        b.workflow_id,
        :waiting_for_approval
      )

    send(view.pid, :refresh)
    assert state(view).command == frozen

    render_submit(view, "bulk_confirm", %{
      "bulk" => %{"reason" => " Reviewed retry "},
      "operation" => "cancel",
      "targets" => []
    })

    url = assert_patch(view)
    eventually(fn -> has_element?(view, "#bulk-progress", "1 accepted · 1 rejected") end)
    assert has_element?(view, "#bulk-receipt", "admitted")
    assert has_element?(view, "[data-bulk-result='#{b.workflow_id}']", "This run changed")
    assert state(view).command.reason == "Reviewed retry"
    {:ok, reopened, _} = live(build_conn(), url)
    assert state(reopened).operation == :retry
    assert state(reopened).command.targets == state(view).command.targets
    refute has_element?(reopened, "#bulk-continue")

    for r <- [a, b] do
      {:ok, page} = Loom.events(DashboardHost.Loom, DashboardHost.Demo.context(), r.workflow_id)
      assert Enum.count(page.events, &(&1.type == "workflow_retry_requested")) == 1
      refute Enum.any?(page.events, &(&1.type == "workflow_stopping"))
    end
  end

  test "retry opt-in and current host and native authority are required at confirmation" do
    for permission <- [:allow_bulk, :allow_actions, :allow_native_actions] do
      a = retryable("Bulk retry revoked #{permission}")
      view = open("Bulk retry revoked #{permission}")
      retry_mode(view)
      select(view, a)
      preview(view)
      Application.put_env(:dashboard_host, permission, false)
      confirm(view)
      eventually(fn -> not state(view).busy end)
      unchanged(a)
      Application.delete_env(:dashboard_host, permission)
    end

    a = retryable("Bulk retry legacy")
    view = open("Bulk retry legacy")

    :sys.replace_state(view.pid, fn s ->
      put_in(s.socket.assigns.resolver, CancellationOnlyHost)
    end)

    send(view.pid, :refresh)
    refute has_element?(view, "#bulk-mode-retry")
    render_click(view, "bulk_operation", %{"operation" => "retry"})
    assert state(view).operation == :cancel
    unchanged(a)
  end

  test "retry worker rechecks authority and read revocation discards frozen evidence" do
    a = retryable("Bulk retry async")
    view = open("Bulk retry async")
    retry_mode(view)
    select(view, a)
    preview(view)
    Application.put_env(:dashboard_host, :allow_reads, false)
    send(view.pid, :refresh)
    eventually(fn -> has_element?(view, ".loom-error") end)
    assert state(view).selection == %{}
    assert state(view).command == nil
    Application.delete_env(:dashboard_host, :allow_reads)
    send(view.pid, :refresh)
    eventually(fn -> has_element?(view, "#runs-table") end)
    retry_mode(view)
    select(view, a)
    preview(view)
    Application.put_env(:dashboard_host, :bulk_test_owner, {self(), view.pid})
    :sys.replace_state(view.pid, fn s -> put_in(s.socket.assigns.resolver, BlockingHost) end)
    confirm(view)
    assert_patch(view)
    assert_receive {:bulk_worker, worker, _}, 1000
    render_click(view, "bulk_operation", %{"operation" => "cancel"})
    assert state(view).operation == :retry
    Application.put_env(:dashboard_host, :allow_bulk, false)
    send(worker, :continue)
    eventually(fn -> not state(view).busy end)
    unchanged(a)
  end

  test "selection survives filters, exact revisions produce mixed outcomes, and reload only reads" do
    a = run("Bulk frozen A")
    b = run("Bulk frozen B")
    c = run("Bulk untouched C")
    view = open("Bulk frozen")
    # Client IDs and revisions cannot substitute an undisplayed target or snapshot.
    render_click(view, "bulk_toggle", %{
      "id" => c.workflow_id,
      "revision" => to_string(c.revision)
    })

    render_click(view, "bulk_toggle", %{"id" => a.workflow_id, "revision" => "999999"})
    assert state(view).selection == %{}
    select(view, a)
    view |> form("#run-filters", filters: %{q: "Bulk frozen B", status: ""}) |> render_change()
    assert_patch(view)
    assert has_element?(view, "#bulk-selection-count", "1 / 20")
    select(view, b)
    preview(view)
    assert has_element?(view, "[data-bulk-target='#{a.workflow_id}']")
    assert has_element?(view, "#bulk-confirm[phx-auto-recover='ignore']")
    command = state(view).command
    confirm(view, "  ")
    assert has_element?(view, "#bulk-notice", "Enter a cancellation reason")
    unchanged(a)

    {:ok, _} =
      Loom.cancel(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        Loom.Workflow.cancellation(b, "bulk-external-change", "Changed elsewhere")
      )

    confirm(view)
    url = assert_patch(view)
    assert URI.decode_query(URI.parse(url).query)["batch"] == command.command_id
    # A repeated submission cannot replace the frozen reason or launch another job.
    render_submit(view, "bulk_confirm", %{
      "bulk" => %{"reason" => "forged replacement"},
      "targets" => [c.workflow_id]
    })

    eventually(fn -> has_element?(view, "#bulk-progress", "1 accepted · 1 rejected") end)
    assert has_element?(view, "[data-bulk-result='#{b.workflow_id}']", "This run changed")
    assert state(view).command.reason == "Reviewed batch"
    unchanged(c)
    {:ok, reopened, _} = live(build_conn(), url)
    assert has_element?(reopened, "#bulk-progress", "Batch processed")
    refute has_element?(reopened, "#bulk-continue")
    assert state(reopened).command == state(view).command
    {:ok, page} = Loom.events(DashboardHost.Loom, DashboardHost.Demo.context(), a.workflow_id)
    assert Enum.count(page.events, &(&1.type == "workflow_stopping")) == 1
  end

  test "selection is capped across pagination and unconfirmed reload discards it" do
    runs = for n <- 1..21, do: run("Bulk bounded #{n}")
    view = open("Bulk bounded")
    shown = :sys.get_state(view.pid).socket.assigns.runs
    for r <- shown, do: select(view, r)
    assert has_element?(view, "#bulk-selection-count", "20 / 20")
    assigns = :sys.get_state(view.pid).socket.assigns
    params = Map.put(assigns.params, "cursor", assigns.next_cursor) |> Map.delete("id")
    url = Loom.Dashboard.Live.path("/loom", params)
    render_patch(view, url)
    last = Enum.find(runs, fn r -> not Enum.any?(shown, &(&1.workflow_id == r.workflow_id)) end)
    select(view, last)
    assert has_element?(view, "#bulk-notice", "at most 20")
    assert map_size(state(view).selection) == 20
    preview(view)
    assert length(state(view).command.targets) == 20
    {:ok, reopened, _} = live(build_conn(), url)
    assert state(reopened).selection == %{}
    refute has_element?(reopened, "#bulk-preview-panel")
  end

  test "UI and native permissions are rechecked at confirmation" do
    for permission <- [:allow_bulk, :allow_actions, :allow_native_actions] do
      a = run("Bulk revoked #{permission}")
      view = open("Bulk revoked #{permission}")
      select(view, a)
      preview(view)
      Application.put_env(:dashboard_host, permission, false)
      confirm(view)
      eventually(fn -> not state(view).busy end)
      unchanged(a)
      Application.delete_env(:dashboard_host, permission)
    end
  end

  test "read revocation clears previews and stored results; unknown batch does not dispatch" do
    a = run("Bulk revoked read")
    view = open("Bulk revoked read")
    select(view, a)
    preview(view)
    Application.put_env(:dashboard_host, :allow_reads, false)
    send(view.pid, :refresh)
    eventually(fn -> has_element?(view, ".loom-error") end)
    assert state(view).command == nil
    Application.delete_env(:dashboard_host, :allow_reads)
    send(view.pid, :refresh)
    eventually(fn -> has_element?(view, "#runs-table") end)
    select(view, a)
    preview(view)
    confirm(view)
    url = assert_patch(view)
    eventually(fn -> has_element?(view, "#bulk-progress", "Batch processed") end)
    Application.put_env(:dashboard_host, :allow_reads, false)
    send(view.pid, :refresh)
    eventually(fn -> has_element?(view, ".loom-error") end)
    refute has_element?(view, "#bulk-receipt")
    Application.delete_env(:dashboard_host, :allow_reads)

    {:ok, other, _} =
      live(build_conn(), String.replace(url, "batch=dashboard-bulk-", "batch=unknown-"))

    assert has_element?(other, "#bulk-notice", "Batch not available")
    refute has_element?(other, "#bulk-continue")
  end

  test "reconnected pending batches only resume on explicit click and mask revoked outcomes" do
    table = :ets.new(:bulk_policy, [:public, :set])
    entry = %{module: DashboardHost.Operation, options: %{}, effect: :read_only}

    instance =
      start_supervised!(
        {Loom,
         id: "bulk-ui-partial",
         storage: :ets,
         authorization: %{module: PartialPolicy, options: %{table: table}},
         operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}}
      )

    context = DashboardHost.Demo.context()
    access = %{instance: instance, context: context, title: "Partial batch"}
    Application.put_env(:dashboard_host, :bulk_test_access, access)

    runs =
      for id <- ["partial-a", "partial-b"] do
        command = Loom.Workflow.submission(Loom.Testing.fixture(), id, id, %{"mode" => "wait"})
        {:ok, %{workflow_id: workflow}} = Loom.submit(instance, context, command)

        {:ok, snapshot} =
          Loom.Testing.await_status(instance, context, workflow, :waiting_for_approval)

        snapshot
      end

    command =
      Loom.Workflow.bulk_cancellation(runs, "partial-ui-batch", "Resume reviewed selection")

    :ets.insert(table, {:pause_after_one, true})

    assert {:ok, %{status: :pending, counts: %{accepted: 1, pending: 1}}} =
             Loom.bulk_cancel(instance, context, command)

    :ets.delete(table, :pause_after_one)
    :ets.delete(table, :deny_bulk)
    url = "/loom?batch=partial-ui-batch"

    for _ <- 1..2 do
      {:ok, view, _} = live(build_conn(), "/loom")
      :sys.replace_state(view.pid, fn s -> put_in(s.socket.assigns.resolver, PartialHost) end)
      render_patch(view, url)
      assert has_element?(view, "#bulk-progress", "1 accepted · 0 rejected · 1 pending")
      send(view.pid, :refresh)
      assert has_element?(view, "#bulk-continue")
      assert {:ok, %{status: :pending}} = Loom.bulk_result(instance, context, command.command_id)
    end

    {:ok, view, _} = live(build_conn(), "/loom")
    :sys.replace_state(view.pid, fn s -> put_in(s.socket.assigns.resolver, PartialHost) end)
    render_patch(view, url)
    render_click(view, "bulk_continue", %{"reason" => "forged", "targets" => []})
    assert_patch(view)
    eventually(fn -> has_element?(view, "#bulk-progress", "2 accepted") end)
    assert state(view).command.reason == command.reason
    # Completed targets no longer offer UI cancellation; continuation checks only pending ones.
    for run <- runs do
      {:ok, page} = Loom.events(instance, context, run.workflow_id)
      assert Enum.count(page.events, &(&1.type == "workflow_stopping")) == 1
    end

    hidden = hd(runs).workflow_id
    :ets.insert(table, {{:hide, hidden}, true})
    send(view.pid, :refresh)
    eventually(fn -> has_element?(view, "[data-bulk-result='#{hidden}']", "Withheld") end)
    refute has_element?(view, "[data-bulk-result='#{hidden}']", "Accepted")
    view |> element("#bulk-close") |> render_click()
    assert_patch(view)
    refute has_element?(view, "#bulk-receipt")
    assert {:ok, %{status: :complete}} = Loom.bulk_result(instance, context, command.command_id)
  end

  test "pending retry bookmarks preserve exact attempts and require retry opt-in to continue" do
    table = :ets.new(:bulk_retry_policy, [:public, :set])
    entry = %{module: DashboardHost.Operation, options: %{}, effect: :read_only}

    instance =
      start_supervised!(
        {Loom,
         id: "bulk-retry-ui-partial",
         storage: :ets,
         authorization: %{module: PartialPolicy, options: %{table: table}},
         operations: %{
           {"fixture.effect", "1"} => %{entry | effect: :idempotent_mutation},
           {"fixture.review", "1"} => entry
         }}
      )

    context = DashboardHost.Demo.context()
    access = %{instance: instance, context: context, title: "Partial retry"}
    Application.put_env(:dashboard_host, :bulk_test_access, access)

    definition =
      Loom.Testing.fixture()
      |> update_in([:steps], fn steps ->
        Enum.map(steps, fn
          %{id: "draft"} = step -> %{step | operation: "fixture.effect"}
          step -> step
        end)
      end)

    runs =
      for id <- ["partial-retry-a", "partial-retry-b"] do
        command = Loom.Workflow.submission(definition, id, id, %{"mode" => "retryable"})
        {:ok, %{workflow_id: workflow}} = Loom.submit(instance, context, command)
        {:ok, run} = Loom.Testing.await_status(instance, context, workflow, :suspended)
        attempt = hd(hd(run.steps).attempts)

        {:ok, _} =
          Loom.reconcile(
            instance,
            context,
            Loom.Workflow.reconciliation(run, "draft", attempt.attempt_id, "inspect-" <> id)
          )

        eventually(fn ->
          {:ok, current} = Loom.get(instance, context, workflow)
          current.continuation.retry.eligible
        end)

        {:ok, current} = Loom.get(instance, context, workflow)
        current
      end

    command = Loom.Workflow.bulk_retry(runs, "partial-ui-retry", "Resume verified attempts")
    :ets.insert(table, {:pause_after_one, true})

    assert {:ok, %{status: :pending, counts: %{accepted: 1, pending: 1}}} =
             Loom.bulk_retry(instance, context, command)

    :ets.delete(table, :pause_after_one)
    :ets.delete(table, :deny_bulk)
    url = "/loom?batch=partial-ui-retry"
    {:ok, view, _} = live(build_conn(), "/loom")
    :sys.replace_state(view.pid, fn s -> put_in(s.socket.assigns.resolver, PartialHost) end)
    render_patch(view, url)
    assert has_element?(view, "#bulk-retry", "1 accepted · 0 rejected · 1 pending")
    send(view.pid, :refresh)

    assert Enum.sort_by(state(view).command.targets, & &1.workflow_id) ==
             Enum.sort_by(command.targets, & &1.workflow_id)

    assert {:ok, %{status: :pending}} = Loom.bulk_result(instance, context, command.command_id)

    :sys.replace_state(view.pid, fn s ->
      put_in(s.socket.assigns.resolver, PartialCancellationOnlyHost)
    end)

    send(view.pid, :refresh)
    assert has_element?(view, "#bulk-retry", "1 accepted")
    refute has_element?(view, "#bulk-continue")
    render_click(view, "bulk_continue", %{"operation" => "cancel"})
    assert {:ok, %{status: :pending}} = Loom.bulk_result(instance, context, command.command_id)
    :sys.replace_state(view.pid, fn s -> put_in(s.socket.assigns.resolver, PartialHost) end)
    Application.put_env(:dashboard_host, :allow_bulk, false)
    send(view.pid, :refresh)
    refute has_element?(view, "#bulk-continue")
    render_click(view, "bulk_continue", %{"operation" => "cancel"})
    assert {:ok, %{status: :pending}} = Loom.bulk_result(instance, context, command.command_id)
    Application.delete_env(:dashboard_host, :allow_bulk)
    send(view.pid, :refresh)
    assert has_element?(view, "#bulk-continue")

    render_click(view, "bulk_continue", %{
      "operation" => "cancel",
      "targets" => [],
      "reason" => "forged"
    })

    assert_patch(view)
    eventually(fn -> has_element?(view, "#bulk-progress", "2 accepted") end)
    assert state(view).command.reason == command.reason

    for run <- runs do
      {:ok, page} = Loom.events(instance, context, run.workflow_id)
      assert Enum.count(page.events, &(&1.type == "workflow_retry_requested")) == 1
      refute Enum.any?(page.events, &(&1.type == "workflow_stopping"))
    end

    hidden = hd(runs).workflow_id
    :ets.insert(table, {{:hide, hidden}, true})
    send(view.pid, :refresh)
    eventually(fn -> has_element?(view, "[data-bulk-result='#{hidden}']", "Withheld") end)
    refute has_element?(view, "[data-bulk-result='#{hidden}']", "Accepted")
  end

  test "worker is asynchronous, single flight, and workspace changes discard late completion" do
    a = run("Bulk async switch")
    view = open("Bulk async switch")
    Application.put_env(:dashboard_host, :bulk_test_owner, {self(), view.pid})
    :sys.replace_state(view.pid, fn s -> put_in(s.socket.assigns.resolver, BlockingHost) end)
    select(view, a)
    preview(view)
    confirm(view)
    assert_patch(view)
    assert_receive {:bulk_worker, worker, _}, 1000
    assert has_element?(view, "#bulk-working")
    refute has_element?(view, "#bulk-notice", "Batch not available")
    render_click(view, "bulk_continue", %{})
    render_submit(view, "bulk_confirm", %{"bulk" => %{"reason" => "duplicate"}})
    refute_receive {:bulk_worker, _, _}, 50
    # The LiveView still handles filters while the command worker is blocked.
    view |> form("#run-filters", filters: %{q: "nothing", status: ""}) |> render_change()
    assert_patch(view)
    assert has_element?(view, "#bulk-working")
    ref = Process.monitor(worker)
    render_change(view, "switch_workspace", %{"workspace" => "review"})
    assert_patch(view, "/loom?workspace=review")
    assert_receive {:DOWN, ^ref, :process, ^worker, _}, 1000
    refute has_element?(view, "#bulk-working")
    refute has_element?(view, "#bulk-receipt")
    unchanged(a)
  end

  test "worker rechecks host authority after confirmation" do
    a = run("Bulk async authority")
    view = open("Bulk async authority")
    Application.put_env(:dashboard_host, :bulk_test_owner, {self(), view.pid})
    :sys.replace_state(view.pid, fn s -> put_in(s.socket.assigns.resolver, BlockingHost) end)
    select(view, a)
    preview(view)
    confirm(view)
    assert_patch(view)
    assert_receive {:bulk_worker, worker, _}, 1000
    Application.put_env(:dashboard_host, :allow_actions, false)
    send(worker, :continue)
    eventually(fn -> not state(view).busy end)
    unchanged(a)
    assert has_element?(view, "#bulk-notice", "not authorized")
  end
end
