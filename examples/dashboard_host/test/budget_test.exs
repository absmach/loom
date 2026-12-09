# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.BudgetTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  defmodule BlockingHost do
    defdelegate resolve(session), to: DashboardHost.Access
    defdelegate navigation(session), to: DashboardHost.Access
    defdelegate resolve_target(session, target), to: DashboardHost.Access
    defdelegate budget_actions(access), to: DashboardHost.Access

    def authorize_action(action, access, command) do
      {owner, live} = Application.fetch_env!(:dashboard_host, :budget_test_owner)

      if self() != live do
        send(owner, {:budget_worker, self(), command})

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
            :allow_budget_actions,
            :allow_native_actions,
            :allow_budget,
            :budget_test_owner
          ] do
        Application.delete_env(:dashboard_host, key)
      end

      change(initial.budget_microunits, "Restore test budget")
    end)

    :ok
  end

  defp snapshot(instance \\ DashboardHost.Loom) do
    {:ok, snapshot} = Loom.budget(instance, DashboardHost.Demo.context())
    snapshot
  end

  defp change(limit, reason \\ "External budget change") do
    command =
      Loom.Budget.change(
        snapshot(),
        "test-budget-#{System.unique_integer([:positive])}",
        limit,
        reason
      )

    {:ok, receipt} =
      Loom.set_budget(DashboardHost.Loom, DashboardHost.Demo.context(), command)

    receipt
  end

  defp open do
    {:ok, view, _} = live(build_conn(), "/loom?view=usage")
    view
  end

  defp state(view), do: :sys.get_state(view.pid).socket.assigns.budget
  defp edit(view), do: view |> element("#budget-edit") |> render_click()

  defp preview(view, limit, reason \\ "Reviewed instance budget") do
    view
    |> form("#budget-form",
      budget: %{
        mode: if(limit in [nil, :null], do: "disabled", else: "finite"),
        budget_microunits: if(limit in [nil, :null], do: "", else: to_string(limit)),
        reason: reason
      }
    )
    |> render_submit()
  end

  defp confirm(view), do: view |> element("#budget-confirm") |> render_click()
  defp close(view), do: view |> element("#budget-close") |> render_click()
  defp eventually(fun, remaining \\ 150)
  defp eventually(_, 0), do: flunk("budget outcome did not arrive")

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
    Application.put_env(:dashboard_host, :budget_test_owner, {self(), view.pid})
    :sys.replace_state(view.pid, fn s -> put_in(s.socket.assigns.resolver, BlockingHost) end)
  end

  test "close, reopen and historical receipt links are explicit and passive" do
    before = snapshot()
    view = open()
    edit(view)
    assert preview(view, 0) =~ "Confirm instance-wide budget change"
    assert state(view).command.expected_revision == before.revision
    assert state(view).draft.instance_id == before.instance_id
    assert snapshot() == before
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    receipt = state(view).receipt
    assert receipt.previous_budget_microunits == before.budget_microunits
    assert receipt.budget_microunits == 0
    assert snapshot().budget_microunits == 0
    assert snapshot().enabled
    id = receipt.command_id
    close(view)
    edit(view)
    preview(view, before.budget_microunits)
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    resumed = snapshot()
    render_patch(view, "/loom?budget=" <> id)
    assert state(view).receipt == receipt
    assert state(view).snapshot == resumed
    refute has_element?(view, "#budget-retry")
    render_click(view, "budget_retry", %{})
    assert snapshot() == resumed
    {:ok, reloaded, _} = live(build_conn(), "/loom?budget=" <> id)
    assert state(reloaded).receipt == receipt
    assert snapshot() == resumed
    Application.put_env(:dashboard_host, :allow_budget_actions, false)
    render_patch(reloaded, "/loom?budget=" <> id <> "&q=read-only")
    assert state(reloaded).receipt == receipt
    refute state(reloaded).enabled
    Application.put_env(:dashboard_host, :allow_budget, false)
    render_patch(reloaded, "/loom?budget=" <> id <> "&q=revoked")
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
    view |> form("#run-filters", filters: %{q: "unknown"}) |> render_change()
    assert state(view).command == command
    assert state(view).snapshot.revision == external.revision
    confirm(view)
    eventually(fn -> not state(view).busy end)
    assert render(view) =~ "Instance budget changed after this preview"
    assert state(view).receipt == nil
    assert snapshot().revision == external.revision

    assert {:error, %{code: :not_found}} =
             Loom.budget_result(
               DashboardHost.Loom,
               DashboardHost.Demo.context(),
               command.command_id
             )
  end

  test "all input fields survive live refresh and filter changes before preview" do
    view = open()
    edit(view)

    view
    |> form("#budget-form",
      budget: %{mode: "finite", budget_microunits: "0", reason: "Drain for maintenance"}
    )
    |> render_change()

    render_patch(view, "/loom?view=usage&q=filter-with-draft")

    assert state(view).fields == %{
             mode: "finite",
             budget_microunits: "0",
             reason: "Drain for maintenance"
           }

    assert has_element?(view, "#budget-limit[value='0']")
    assert view |> element("#budget-reason") |> render() =~ "Drain for maintenance"
    assert state(view).command == nil
  end

  test "invalid input and forged browser identities cannot replace the server preview" do
    view = open()
    edit(view)
    before = state(view).draft

    for limit <- ["", "-1", "9007199254740992", "2.5", "4junk"] do
      render_submit(view, "budget_preview", %{
        "budget" => %{"mode" => "finite", "budget_microunits" => limit, "reason" => "why"}
      })

      assert state(view).command == nil
    end

    for reason <- ["   ", String.duplicate("é", 2049)] do
      render_submit(view, "budget_preview", %{
        "budget" => %{"mode" => "finite", "budget_microunits" => "0", "reason" => reason}
      })

      assert state(view).command == nil
    end

    render_submit(view, "budget_preview", %{
      "budget" => %{
        "mode" => "finite",
        "budget_microunits" => "9007199254740991",
        "reason" => " valid ",
        "expected_revision" => "9000",
        "instance_id" => "forged",
        "command_id" => "forged"
      }
    })

    assert state(view).command.expected_revision == before.revision
    assert state(view).command.command_id != "forged"
    assert state(view).command.reason == "valid"
    assert state(view).command.budget_microunits == 9_007_199_254_740_991
    assert snapshot() == before
  end

  @tag :budget
  test "confirmed zero budget refuses cost-bearing operations and raising it does not retry them" do
    view = open()
    edit(view)
    preview(view, 0)
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    assert {:ok, %{workflow_id: id}} = DashboardHost.Demo.submit("Budget UI denial", "remote")
    context = DashboardHost.Demo.context()
    assert {:ok, failed} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :failed)
    draft = Enum.find(failed.steps, &(&1.id == "draft"))

    assert [
             %{
               budget: %{
                 status: :denied,
                 reason: :instance_budget_exhausted,
                 limit_at_admission: 0
               }
             }
           ] = draft.attempts

    close(view)
    edit(view)
    preview(view, 1_000_000)
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    assert {:ok, %{status: :failed} = unchanged} = Loom.get(DashboardHost.Loom, context, id)
    assert unchanged.steps == failed.steps
  end

  test "only an explicit disabled choice bypasses budget checks" do
    change(20)
    view = open()
    edit(view)
    before = snapshot()

    for mode <- ["", "unknown"] do
      render_submit(view, "budget_preview", %{
        "budget" => %{"mode" => mode, "budget_microunits" => "", "reason" => "Reviewed"}
      })

      assert state(view).command == nil
    end

    assert preview(view, nil, "Disable budget checks") =~ "20 → Disabled"
    assert state(view).command.budget_microunits == :null
    assert snapshot() == before
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    assert snapshot().budget_microunits == :null
    assert has_element?(view, "#budget-current[data-limit='disabled']")
    assert has_element?(view, "#budget-receipt[data-limit='disabled']")
  end

  test "worker and admission drafts and receipt bookmarks remain independent of budget changes" do
    view = open()
    view |> element("#usage-runs-back") |> render_click()
    open_view(view, "execution")
    workers = :sys.get_state(view.pid).socket.assigns.capacity.snapshot
    view |> element("#capacity-edit") |> render_click()

    view
    |> form("#capacity-form", capacity: %{max_workers: "0", reason: "Worker draft"})
    |> render_submit()

    worker_command = :sys.get_state(view.pid).socket.assigns.capacity.command
    view |> element("#outstanding-edit") |> render_click()

    view
    |> form("#outstanding-form",
      outstanding: %{mode: "finite", max_outstanding: "20", reason: "Admission draft"}
    )
    |> render_submit()

    admission = :sys.get_state(view.pid).socket.assigns.outstanding
    render_patch(view, "/loom?view=usage")
    edit(view)
    preview(view, 20)
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    receipt = state(view).receipt
    assert :sys.get_state(view.pid).socket.assigns.capacity.command == worker_command
    assert :sys.get_state(view.pid).socket.assigns.outstanding == admission
    assert :sys.get_state(view.pid).socket.assigns.capacity.snapshot == workers

    render_patch(
      view,
      "/loom?capacity=unknown-worker&outstanding=unknown-admission&budget=" <> receipt.command_id
    )

    view |> form("#run-filters", filters: %{q: "filter"}) |> render_change()
    params = :sys.get_state(view.pid).socket.assigns.params
    assert params["capacity"] == "unknown-worker"
    assert params["outstanding"] == "unknown-admission"
    assert params["budget"] == receipt.command_id
    assert state(view).receipt == receipt
    close(view)
    assert :sys.get_state(view.pid).socket.assigns.params["capacity"] == "unknown-worker"
    assert :sys.get_state(view.pid).socket.assigns.params["outstanding"] == "unknown-admission"
    assert state(view).receipt == nil
  end

  test "host opt-in, native management and observation are separate permissions" do
    Application.put_env(:dashboard_host, :allow_budget_actions, false)
    view = open()
    refute has_element?(view, "#budget-control")
    render_click(view, "budget_edit", %{"revision" => to_string(snapshot().revision)})
    assert state(view).draft == nil
    Application.delete_env(:dashboard_host, :allow_budget_actions)
    render_patch(view, "/loom?view=usage&q=permission")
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
    Application.put_env(:dashboard_host, :allow_budget, false)
    render_patch(view, "/loom?view=usage&q=revoked")
    assert state(view).snapshot == nil
    assert state(view).draft == nil
    assert state(view).command == nil
    refute has_element?(view, "#budget-confirm")
    view |> element("#usage-runs-back") |> render_click()
    open_view(view, "execution")
    assert has_element?(view, "#capacity-current")
    assert has_element?(view, "#outstanding-current")
  end

  test "shared budget changes cross scopes, isolated instances stay unchanged and switching clears drafts" do
    sandbox = snapshot(DashboardHost.Sandbox)
    view = open()
    edit(view)
    preview(view, 0)
    confirm(view)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    render_patch(view, "/loom?view=usage&workspace=review")
    assert state(view).snapshot.budget_microunits == 0
    assert state(view).receipt == nil
    assert snapshot(DashboardHost.Sandbox) == sandbox
    edit(view)
    preview(view, 3)
    render_patch(view, "/loom?view=usage&workspace=sandbox")
    assert state(view).draft == nil
    assert state(view).command == nil
    assert state(view).snapshot == sandbox
  end

  test "unknown receipt bookmarks and remounts never recover unconfirmed commands" do
    before = snapshot()
    {:ok, view, _} = live(build_conn(), "/loom?budget=unknown")
    assert render(view) =~ "Receipt not available"
    refute has_element?(view, "#budget-confirm")
    refute has_element?(view, "#budget-retry")
    render_click(view, "budget_confirm", %{})
    render_click(view, "budget_retry", %{})
    assert snapshot() == before
    close(view)
    edit(view)
    preview(view, 0)
    {:ok, reloaded, _} = live(build_conn(), "/loom?view=usage")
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
    assert_receive {:budget_worker, worker, command}, 1000
    render_click(view, "budget_confirm", %{})
    render_click(view, "budget_retry", %{})
    refute_receive {:budget_worker, _, _}, 50
    view |> form("#run-filters", filters: %{q: "still responsive"}) |> render_change()
    assert state(view).busy
    assert state(view).command == command
    Application.put_env(:dashboard_host, :allow_budget_actions, false)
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
    assert_receive {:budget_worker, _worker, command}, 1000

    :sys.replace_state(view.pid, fn s ->
      %{s | socket: Phoenix.LiveView.cancel_async(s.socket, {:budget, command.command_id})}
    end)

    eventually(fn -> state(view).uncertain end)
    assert snapshot() == before
    assert has_element?(view, "#budget-retry")
    view |> element("#budget-retry") |> render_click()
    assert_receive {:budget_worker, worker2, ^command}, 1000
    send(worker2, :continue)
    eventually(fn -> state(view).receipt != nil and not state(view).busy end)
    assert state(view).receipt.command_id == command.command_id
    assert snapshot().revision == before.revision + 1
    refute has_element?(view, "#budget-retry")
  end

  test "leaving the workspace cancels a pending caller and ignores its late result" do
    view = open()
    edit(view)
    preview(view, 0)
    before = snapshot()
    block(view)
    confirm(view)
    assert_receive {:budget_worker, worker, command}, 1000
    render_patch(view, "/loom?view=usage&workspace=sandbox")
    send(worker, :continue)
    assert state(view).command == nil
    assert state(view).snapshot.instance_id != before.instance_id
    assert snapshot() == before

    assert {:error, %{code: :not_found}} =
             Loom.budget_result(
               DashboardHost.Loom,
               DashboardHost.Demo.context(),
               command.command_id
             )
  end

  test "disabled hides the numeric field across refresh and finite restores the draft value" do
    change(20)
    view = open()
    edit(view)

    view
    |> form("#budget-form",
      budget: %{mode: "disabled", budget_microunits: "20", reason: "Accounting review"}
    )
    |> render_change()

    render_patch(view, "/loom?view=usage&q=preserve-disabled")
    assert has_element?(view, "label[for='budget-limit'][hidden]")
    assert has_element?(view, "#budget-limit[readonly][value='20']")

    view
    |> form("#budget-form",
      budget: %{mode: "finite", budget_microunits: "20", reason: "Accounting review"}
    )
    |> render_change()

    refute has_element?(view, "label[for='budget-limit'][hidden]")
    refute has_element?(view, "#budget-limit[readonly]")
    assert has_element?(view, "#budget-limit[value='20']")
    html = preview(view, nil)
    assert html =~ "Disabled skips both instance and workflow budget checks"
    assert html =~ "original mode is restored"
    assert html =~ "unknown accounting history"
    assert snapshot().budget_microunits == 20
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
