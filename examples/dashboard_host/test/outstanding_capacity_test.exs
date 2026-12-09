# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.OutstandingCapacityTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  defmodule BlockingHost do
    defdelegate resolve(session), to: DashboardHost.Access
    defdelegate navigation(session), to: DashboardHost.Access
    defdelegate resolve_target(session, target), to: DashboardHost.Access
    defdelegate outstanding_capacity_actions(access), to: DashboardHost.Access

    def authorize_action(action, access, command) do
      {owner, live} = Application.fetch_env!(:dashboard_host, :outstanding_test_owner)

      if self() != live do
        send(owner, {:outstanding_worker, self(), command})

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
            :allow_outstanding_capacity_actions,
            :allow_native_actions,
            :allow_capacity,
            :outstanding_test_owner
          ] do
        Application.delete_env(:dashboard_host, key)
      end

      change(initial.max_outstanding, "Restore test outstanding")
    end)

    :ok
  end

  defp snapshot(instance \\ DashboardHost.Loom) do
    {:ok, snapshot} = Loom.outstanding_capacity(instance, DashboardHost.Demo.context())
    snapshot
  end

  defp change(limit, reason \\ "External outstanding change") do
    command =
      Loom.Capacity.outstanding_change(
        snapshot(),
        "test-outstanding-#{System.unique_integer([:positive])}",
        limit,
        reason
      )

    {:ok, receipt} =
      Loom.set_outstanding_capacity(DashboardHost.Loom, DashboardHost.Demo.context(), command)

    receipt
  end

  defp open do
    {:ok, view, _} = live(build_conn(), "/loom/execution?resource_tab=capacity")
    view
  end

  defp state(view), do: :sys.get_state(view.pid).socket.assigns.outstanding
  defp edit(view), do: view |> element("#outstanding-edit") |> render_click()

  defp preview(view, limit, reason \\ "Reviewed instance outstanding") do
    view
    |> form("#outstanding-form",
      outstanding: %{
        mode: if(limit in [nil, :null], do: "unlimited", else: "finite"),
        max_outstanding: if(limit in [nil, :null], do: "", else: to_string(limit)),
        reason: reason
      }
    )
    |> render_submit()
  end

  defp confirm(view), do: view |> element("#outstanding-confirm") |> render_click()
  defp close(view), do: view |> element("#outstanding-close") |> render_click()
  defp eventually(fun, remaining \\ 150)
  defp eventually(_, 0), do: flunk("outstanding outcome did not arrive")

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
    Application.put_env(:dashboard_host, :outstanding_test_owner, {self(), view.pid})
    :sys.replace_state(view.pid, fn s -> put_in(s.socket.assigns.resolver, BlockingHost) end)
  end

  defp filter_cohort(view, query) do
    view |> element("#execution-back-runs") |> render_click()
    view |> form("#run-filters", filters: %{q: query}) |> render_change()
    open_view(view, "execution")
  end

  test "close, reopen and historical receipt links are explicit and passive" do
    before = snapshot()
    view = open()
    edit(view)
    assert preview(view, 0) =~ "Confirm instance-wide admission change"
    assert state(view).command.expected_revision == before.revision
    assert state(view).draft.instance_id == before.instance_id
    assert snapshot() == before
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    receipt = state(view).receipt
    assert receipt.previous_max_outstanding == before.max_outstanding
    assert receipt.max_outstanding == 0
    assert snapshot().admission_closed
    id = receipt.command_id
    close(view)
    edit(view)
    preview(view, before.max_outstanding)
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    resumed = snapshot()
    render_patch(view, "/loom/execution?outstanding=" <> id)
    assert state(view).receipt == receipt
    assert state(view).snapshot == resumed
    refute has_element?(view, "#outstanding-retry")
    render_click(view, "outstanding_retry", %{})
    assert snapshot() == resumed
    {:ok, reloaded, _} = live(build_conn(), "/loom/execution?outstanding=" <> id)
    assert state(reloaded).receipt == receipt
    assert snapshot() == resumed
    Application.put_env(:dashboard_host, :allow_outstanding_capacity_actions, false)
    render_patch(reloaded, "/loom/execution?outstanding=" <> id <> "&q=read-only")
    assert state(reloaded).receipt == receipt
    refute state(reloaded).enabled
    Application.put_env(:dashboard_host, :allow_capacity, false)
    render_patch(reloaded, "/loom/execution?outstanding=" <> id <> "&q=revoked")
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
    assert render(view) =~ "Admission capacity changed after this preview"
    assert state(view).receipt == nil
    assert snapshot().revision == external.revision

    assert {:error, %{code: :not_found}} =
             Loom.outstanding_capacity_result(
               DashboardHost.Loom,
               DashboardHost.Demo.context(),
               command.command_id
             )
  end

  test "all input fields survive live refresh and filter changes before preview" do
    view = open()
    edit(view)

    view
    |> form("#outstanding-form",
      outstanding: %{mode: "finite", max_outstanding: "0", reason: "Drain for maintenance"}
    )
    |> render_change()

    render_patch(view, "/loom/execution?resource_tab=capacity&q=filter-with-draft")

    assert state(view).fields == %{
             mode: "finite",
             max_outstanding: "0",
             reason: "Drain for maintenance"
           }

    assert has_element?(view, "#outstanding-limit[value='0']")
    assert view |> element("#outstanding-reason") |> render() =~ "Drain for maintenance"
    assert state(view).command == nil
  end

  test "invalid input and forged browser identities cannot replace the server preview" do
    view = open()
    edit(view)
    before = state(view).draft

    for limit <- ["", "-1", "1000001", "2.5", "4junk"] do
      render_submit(view, "outstanding_preview", %{
        "outstanding" => %{"mode" => "finite", "max_outstanding" => limit, "reason" => "why"}
      })

      assert state(view).command == nil
    end

    for reason <- ["   ", String.duplicate("é", 2049)] do
      render_submit(view, "outstanding_preview", %{
        "outstanding" => %{"mode" => "finite", "max_outstanding" => "0", "reason" => reason}
      })

      assert state(view).command == nil
    end

    render_submit(view, "outstanding_preview", %{
      "outstanding" => %{
        "mode" => "finite",
        "max_outstanding" => "1000000",
        "reason" => " valid ",
        "expected_revision" => "9000",
        "instance_id" => "forged",
        "command_id" => "forged"
      }
    })

    assert state(view).command.expected_revision == before.revision
    assert state(view).command.command_id != "forged"
    assert state(view).command.reason == "valid"
    assert state(view).command.max_outstanding == 1_000_000
    assert snapshot() == before
  end

  test "confirmed closure refuses newly ready operations and reopening does not retry them" do
    view = open()
    edit(view)
    preview(view, 0)
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    assert {:ok, %{workflow_id: id}} = DashboardHost.Demo.submit("Admission UI denial")
    context = DashboardHost.Demo.context()
    assert {:ok, failed} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :failed)
    draft = Enum.find(failed.steps, &(&1.id == "draft"))
    assert [%{capacity: %{status: :denied, limit_at_admission: 0}}] = draft.attempts
    close(view)
    edit(view)
    preview(view, nil)
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    assert {:ok, %{status: :failed} = unchanged} = Loom.get(DashboardHost.Loom, context, id)
    assert unchanged.steps == failed.steps
  end

  test "only an explicit unlimited choice removes the admission ceiling" do
    change(20)
    view = open()
    edit(view)
    before = snapshot()

    for mode <- ["", "unknown"] do
      render_submit(view, "outstanding_preview", %{
        "outstanding" => %{"mode" => mode, "max_outstanding" => "", "reason" => "Reviewed"}
      })

      assert state(view).command == nil
    end

    assert preview(view, nil, "Remove the admission ceiling") =~ "20 → Unlimited"
    assert state(view).command.max_outstanding == :null
    assert snapshot() == before
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    assert snapshot().max_outstanding == :null
    assert has_element?(view, "#outstanding-current[data-limit='unlimited']")
    assert has_element?(view, "#outstanding-receipt[data-limit='unlimited']")
  end

  test "worker drafts and receipt bookmarks remain independent of admission changes" do
    view = open()
    workers = :sys.get_state(view.pid).socket.assigns.capacity.snapshot
    view |> element("#capacity-edit") |> render_click()

    view
    |> form("#capacity-form", capacity: %{max_workers: "0", reason: "Worker draft"})
    |> render_submit()

    worker_command = :sys.get_state(view.pid).socket.assigns.capacity.command
    edit(view)
    preview(view, 20)
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    receipt = state(view).receipt
    assert :sys.get_state(view.pid).socket.assigns.capacity.command == worker_command
    assert :sys.get_state(view.pid).socket.assigns.capacity.snapshot == workers

    render_patch(
      view,
      "/loom/execution?capacity=unknown-worker&outstanding=" <> receipt.command_id
    )

    filter_cohort(view, "filter")
    params = :sys.get_state(view.pid).socket.assigns.params
    assert params["capacity"] == "unknown-worker"
    assert params["outstanding"] == receipt.command_id
    assert state(view).receipt == receipt
    close(view)
    assert :sys.get_state(view.pid).socket.assigns.params["capacity"] == "unknown-worker"
    assert state(view).receipt == nil
  end

  test "host opt-in, native management and observation are separate permissions" do
    Application.put_env(:dashboard_host, :allow_outstanding_capacity_actions, false)
    view = open()
    refute has_element?(view, "#outstanding-control")
    render_click(view, "outstanding_edit", %{"revision" => to_string(snapshot().revision)})
    assert state(view).draft == nil
    Application.delete_env(:dashboard_host, :allow_outstanding_capacity_actions)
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
    refute has_element?(view, "#outstanding-confirm")
  end

  test "shared admission changes cross scopes, isolated instances stay unchanged and switching clears drafts" do
    sandbox = snapshot(DashboardHost.Sandbox)
    view = open()
    edit(view)
    preview(view, 0)
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    render_patch(view, "/loom/execution?resource_tab=capacity&workspace=review")
    assert state(view).snapshot.admission_closed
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
    {:ok, view, _} = live(build_conn(), "/loom/execution?outstanding=unknown")
    assert render(view) =~ "Receipt not available"
    refute has_element?(view, "#outstanding-confirm")
    refute has_element?(view, "#outstanding-retry")
    render_click(view, "outstanding_confirm", %{})
    render_click(view, "outstanding_retry", %{})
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
    assert_receive {:outstanding_worker, worker, command}, 1000
    render_click(view, "outstanding_confirm", %{})
    render_click(view, "outstanding_retry", %{})
    refute_receive {:outstanding_worker, _, _}, 50
    filter_cohort(view, "still responsive")
    assert state(view).busy
    assert state(view).command == command
    Application.put_env(:dashboard_host, :allow_outstanding_capacity_actions, false)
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
    assert_receive {:outstanding_worker, _worker, command}, 1000

    :sys.replace_state(view.pid, fn s ->
      %{s | socket: Phoenix.LiveView.cancel_async(s.socket, {:outstanding, command.command_id})}
    end)

    eventually(fn -> state(view).uncertain end)
    assert snapshot() == before
    assert has_element?(view, "#outstanding-retry")
    view |> element("#outstanding-retry") |> render_click()
    assert_receive {:outstanding_worker, worker2, ^command}, 1000
    send(worker2, :continue)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    assert state(view).receipt.command_id == command.command_id
    assert snapshot().revision == before.revision + 1
    refute has_element?(view, "#outstanding-retry")
  end

  test "leaving the workspace cancels a pending caller and ignores its late result" do
    view = open()
    edit(view)
    preview(view, 0)
    before = snapshot()
    block(view)
    confirm(view)
    assert_receive {:outstanding_worker, worker, command}, 1000
    render_patch(view, "/loom/execution?resource_tab=capacity&workspace=sandbox")
    send(worker, :continue)
    assert state(view).command == nil
    assert state(view).snapshot.instance_id != before.instance_id
    assert snapshot() == before

    assert {:error, %{code: :not_found}} =
             Loom.outstanding_capacity_result(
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
