# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.CapacityTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  defmodule BlockingHost do
    defdelegate resolve(session), to: DashboardHost.Access
    defdelegate navigation(session), to: DashboardHost.Access
    defdelegate resolve_target(session, target), to: DashboardHost.Access
    defdelegate capacity_actions(access), to: DashboardHost.Access

    def authorize_action(action, access, command) do
      {owner, live} = Application.fetch_env!(:dashboard_host, :capacity_test_owner)

      if self() != live do
        send(owner, {:capacity_worker, self(), command})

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

  setup do
    initial = snapshot()

    on_exit(fn ->
      for key <- [
            :allow_actions,
            :allow_capacity_actions,
            :allow_native_actions,
            :allow_capacity,
            :capacity_test_owner
          ] do
        Application.delete_env(:dashboard_host, key)
      end

      change(initial.max_workers, "Restore test capacity")
    end)

    :ok
  end

  defp snapshot(instance \\ DashboardHost.Loom) do
    {:ok, snapshot} = Loom.capacity(instance, DashboardHost.Demo.context())
    snapshot
  end

  defp change(limit, reason \\ "External capacity change") do
    command =
      Loom.Capacity.change(
        snapshot(),
        "test-capacity-#{System.unique_integer([:positive])}",
        limit,
        reason
      )

    {:ok, receipt} = Loom.set_capacity(DashboardHost.Loom, DashboardHost.Demo.context(), command)
    receipt
  end

  defp open do
    {:ok, view, _} = live(build_conn(), "/loom/execution?resource_tab=capacity")
    view
  end

  defp state(view), do: :sys.get_state(view.pid).socket.assigns.capacity
  defp edit(view), do: view |> element("#capacity-edit") |> render_click()

  defp preview(view, limit, reason \\ "Reviewed instance capacity") do
    view
    |> form("#capacity-form", capacity: %{max_workers: to_string(limit), reason: reason})
    |> render_submit()
  end

  defp confirm(view), do: view |> element("#capacity-confirm") |> render_click()
  defp close(view), do: view |> element("#capacity-close") |> render_click()
  defp eventually(fun, remaining \\ 150)
  defp eventually(_, 0), do: flunk("capacity outcome did not arrive")

  defp eventually(fun, remaining) do
    if fun.(),
      do: :ok,
      else:
        (
          Process.sleep(20)
          eventually(fun, remaining - 1)
        )
  end

  defp block(view) do
    Application.put_env(:dashboard_host, :capacity_test_owner, {self(), view.pid})
    :sys.replace_state(view.pid, fn s -> put_in(s.socket.assigns.resolver, BlockingHost) end)
  end

  defp filter_cohort(view, query) do
    view |> element("#execution-back-runs") |> render_click()
    view |> form("#run-filters", filters: %{q: query}) |> render_change()
    open_view(view, "execution")
  end

  test "reservation panel observes runtime outstanding limit independently of worker controls" do
    context = DashboardHost.Demo.context()
    {:ok, initial} = Loom.outstanding_capacity(DashboardHost.Loom, context)

    on_exit(fn ->
      {:ok, current} = Loom.outstanding_capacity(DashboardHost.Loom, context)

      command =
        Loom.Capacity.outstanding_change(
          current,
          "restore-outstanding-#{System.unique_integer([:positive])}",
          initial.max_outstanding,
          "Restore fixture limit"
        )

      assert {:ok, _} = Loom.set_outstanding_capacity(DashboardHost.Loom, context, command)
    end)

    view = open()
    workers = state(view).snapshot

    command =
      Loom.Capacity.outstanding_change(
        initial,
        "dashboard-outstanding-#{System.unique_integer([:positive])}",
        1_000_000,
        "Review shared reservation ceiling"
      )

    assert {:ok, _} = Loom.set_outstanding_capacity(DashboardHost.Loom, context, command)
    render_patch(view, "/loom/execution?resource_tab=capacity&q=outstanding-limit")
    assert view |> element("#reservations-limit strong") |> render() =~ "1000000"
    assert state(view).snapshot == workers
    render_patch(view, "/loom/execution?resource_tab=capacity&workspace=review")
    assert view |> element("#reservations-limit strong") |> render() =~ "1000000"
    render_patch(view, "/loom/execution?resource_tab=capacity&workspace=sandbox")
    assert view |> element("#reservations-limit strong") |> render() =~ "Unlimited"
  end

  test "pause, resume and historical receipt links are explicit and passive" do
    before = snapshot()
    view = open()
    edit(view)
    assert preview(view, 0) =~ "Confirm instance-wide change"
    assert state(view).command.expected_revision == before.revision
    assert state(view).draft.instance_id == before.instance_id
    assert snapshot() == before
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    receipt = state(view).receipt
    assert receipt.previous_max_workers == before.max_workers
    assert receipt.max_workers == 0
    assert snapshot().paused
    id = receipt.command_id
    close(view)
    edit(view)
    preview(view, before.max_workers)
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    resumed = snapshot()
    render_patch(view, "/loom/execution?capacity=" <> id)
    assert state(view).receipt == receipt
    assert state(view).snapshot == resumed
    refute has_element?(view, "#capacity-retry")
    render_click(view, "capacity_retry", %{})
    assert snapshot() == resumed
    {:ok, reloaded, _} = live(build_conn(), "/loom/execution?capacity=" <> id)
    assert state(reloaded).receipt == receipt
    assert snapshot() == resumed
    Application.put_env(:dashboard_host, :allow_capacity_actions, false)
    render_patch(reloaded, "/loom/execution?capacity=" <> id <> "&q=read-only")
    assert state(reloaded).receipt == receipt
    refute state(reloaded).enabled
    Application.put_env(:dashboard_host, :allow_capacity, false)
    render_patch(reloaded, "/loom/execution?capacity=" <> id <> "&q=revoked")
    assert state(reloaded).receipt == nil
    assert state(reloaded).snapshot == nil
  end

  test "a frozen preview stays frozen across filters and rejects an external revision change" do
    view = open()
    edit(view)
    frozen = state(view).draft
    external = change(7)
    preview(view, 0)
    command = state(view).command
    assert command.expected_revision == frozen.revision
    filter_cohort(view, "unknown")
    assert state(view).command == command
    assert state(view).snapshot.revision == external.revision
    confirm(view)
    eventually(fn -> not state(view).busy end)
    assert render(view) =~ "Capacity changed after this preview"
    assert state(view).receipt == nil
    assert snapshot().revision == external.revision

    assert {:error, %{code: :not_found}} =
             Loom.capacity_result(
               DashboardHost.Loom,
               DashboardHost.Demo.context(),
               command.command_id
             )
  end

  test "both input fields survive live refresh and filter changes before preview" do
    view = open()
    edit(view)

    view
    |> form("#capacity-form", capacity: %{max_workers: "0", reason: "Drain for maintenance"})
    |> render_change()

    render_patch(view, "/loom/execution?resource_tab=capacity&q=filter-with-draft")
    assert state(view).fields == %{max_workers: "0", reason: "Drain for maintenance"}
    assert has_element?(view, "#capacity-workers[value='0']")
    assert view |> element("#capacity-reason") |> render() =~ "Drain for maintenance"
    assert state(view).command == nil
  end

  test "invalid input and forged browser identities cannot replace the server preview" do
    view = open()
    edit(view)
    before = state(view).draft

    for limit <- ["-1", "1025", "2.5", "4junk"] do
      render_submit(view, "capacity_preview", %{
        "capacity" => %{"max_workers" => limit, "reason" => "why"}
      })

      assert state(view).command == nil
    end

    for reason <- ["   ", String.duplicate("é", 2049)] do
      render_submit(view, "capacity_preview", %{
        "capacity" => %{"max_workers" => "0", "reason" => reason}
      })

      assert state(view).command == nil
    end

    render_submit(view, "capacity_preview", %{
      "capacity" => %{
        "max_workers" => "1024",
        "reason" => " valid ",
        "expected_revision" => "9000",
        "instance_id" => "forged",
        "command_id" => "forged"
      }
    })

    assert state(view).command.expected_revision == before.revision
    assert state(view).command.command_id != "forged"
    assert state(view).command.reason == "valid"
    assert state(view).command.max_workers == 1024
    assert snapshot() == before
  end

  test "host opt-in, native management and observation are separate permissions" do
    Application.put_env(:dashboard_host, :allow_capacity_actions, false)
    view = open()
    refute has_element?(view, "#capacity-control")
    render_click(view, "capacity_edit", %{"revision" => to_string(snapshot().revision)})
    assert state(view).draft == nil
    Application.delete_env(:dashboard_host, :allow_capacity_actions)
    render_patch(view, "/loom/execution?resource_tab=capacity&q=permission")
    edit(view)
    preview(view, 0)
    before = snapshot()
    Application.put_env(:dashboard_host, :allow_native_actions, false)
    confirm(view)
    eventually(fn -> not state(view).busy end)
    assert render(view) =~ "no longer authorized"
    assert snapshot() == before
    close(view)
    edit(view)
    preview(view, 0)
    Application.put_env(:dashboard_host, :allow_capacity, false)
    render_patch(view, "/loom/execution?resource_tab=capacity&q=revoked")
    assert state(view).snapshot == nil
    assert state(view).draft == nil
    assert state(view).command == nil
    refute has_element?(view, "#capacity-confirm")
  end

  test "shared instance changes cross scopes, separate instance stays unchanged, drafts clear on switching" do
    sandbox = snapshot(DashboardHost.Sandbox)
    view = open()
    edit(view)
    preview(view, 0)
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    render_patch(view, "/loom/execution?resource_tab=capacity&workspace=review")
    assert state(view).snapshot.paused
    assert state(view).receipt == nil
    assert snapshot(DashboardHost.Sandbox) == sandbox
    edit(view)
    preview(view, 3)
    render_patch(view, "/loom/execution?resource_tab=capacity&workspace=sandbox")
    assert state(view).draft == nil
    assert state(view).command == nil
    assert state(view).snapshot == sandbox
  end

  test "unknown receipt bookmarks and remounts never recover unconfirmed commands" do
    before = snapshot()
    {:ok, view, _} = live(build_conn(), "/loom/execution?capacity=unknown")
    assert render(view) =~ "Receipt not available"
    refute has_element?(view, "#capacity-confirm")
    refute has_element?(view, "#capacity-retry")
    render_click(view, "capacity_confirm", %{})
    render_click(view, "capacity_retry", %{})
    assert snapshot() == before
    close(view)
    edit(view)
    preview(view, 0)
    {:ok, reloaded, _} = live(build_conn(), "/loom/execution?resource_tab=capacity")
    assert state(reloaded).command == nil
    assert snapshot() == before
  end

  test "worker rechecks host authority, stays single-flight and allows filtering" do
    view = open()
    edit(view)
    preview(view, 0)
    before = snapshot()
    block(view)
    confirm(view)
    assert_receive {:capacity_worker, worker, command}, 1000
    render_click(view, "capacity_confirm", %{})
    render_click(view, "capacity_retry", %{})
    refute_receive {:capacity_worker, _, _}, 50
    filter_cohort(view, "still responsive")
    assert state(view).busy
    assert state(view).command == command
    Application.put_env(:dashboard_host, :allow_capacity_actions, false)
    send(worker, :continue)
    eventually(fn -> not state(view).busy end)
    assert snapshot() == before
    assert state(view).receipt == nil
  end

  test "uncertain caller loss permits only explicit identical retry and receipt recovery" do
    view = open()
    edit(view)
    preview(view, 0)
    before = snapshot()
    block(view)
    confirm(view)
    assert_receive {:capacity_worker, _worker, command}, 1000

    :sys.replace_state(view.pid, fn s ->
      %{s | socket: Phoenix.LiveView.cancel_async(s.socket, {:capacity, command.command_id})}
    end)

    eventually(fn -> state(view).uncertain end)
    assert snapshot() == before
    assert has_element?(view, "#capacity-retry")
    view |> element("#capacity-retry") |> render_click()
    assert_receive {:capacity_worker, worker2, ^command}, 1000
    send(worker2, :continue)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    assert state(view).receipt.command_id == command.command_id
    assert snapshot().revision == before.revision + 1
    refute has_element?(view, "#capacity-retry")
  end

  test "leaving the workspace cancels a pending caller and ignores its late result" do
    view = open()
    edit(view)
    preview(view, 0)
    before = snapshot()
    block(view)
    confirm(view)
    assert_receive {:capacity_worker, worker, command}, 1000
    render_patch(view, "/loom/execution?resource_tab=capacity&workspace=sandbox")
    send(worker, :continue)
    assert state(view).command == nil
    assert state(view).snapshot.instance_id != before.instance_id
    assert snapshot() == before

    assert {:error, %{code: :not_found}} =
             Loom.capacity_result(
               DashboardHost.Loom,
               DashboardHost.Demo.context(),
               command.command_id
             )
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
