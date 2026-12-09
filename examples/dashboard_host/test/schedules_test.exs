# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.SchedulesTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint
  alias Loom.Dashboard.Schedules

  defmodule BlockingHost do
    defdelegate resolve(session), to: DashboardHost.Access
    defdelegate navigation(session), to: DashboardHost.Access
    defdelegate resolve_target(session, target), to: DashboardHost.Access
    defdelegate schedule_actions(access), to: DashboardHost.Access
    defdelegate schedule_templates(access), to: DashboardHost.Access

    def authorize_action(action, access, command) do
      {owner, live} = Application.fetch_env!(:dashboard_host, :schedule_test_owner)

      if self() != live do
        send(owner, {:schedule_worker, self(), command})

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

  defmodule LegacyHost do
    defdelegate resolve(session), to: DashboardHost.Access
  end

  defmodule ReadHost do
    def schedule_actions(_), do: [:read, :create_schedule]
  end

  defmodule BadHost do
    def schedule_actions(_), do: [:read, "create_schedule"]
  end

  setup do
    on_exit(fn ->
      for key <- [
            :allow_actions,
            :allow_schedule_view,
            :schedule_actions,
            :schedule_templates,
            :allow_schedule_reads,
            :allow_schedule_runs,
            :allow_native_actions,
            :allow_reads,
            :schedule_test_owner
          ],
          do: Application.delete_env(:dashboard_host, key)
    end)

    :ok
  end

  defp context, do: DashboardHost.Demo.context()
  defp unique, do: "schedule-test-#{System.unique_integer([:positive, :monotonic])}"
  defp state(view), do: :sys.get_state(view.pid).socket.assigns.schedules

  defp open(params \\ %{}) do
    {:ok, view, _} = live(build_conn(), Schedules.path("/loom", params))
    view
  end

  defp snapshot(id) do
    {:ok, s} = Loom.schedule(DashboardHost.Loom, context(), id)
    s
  end

  defp seed do
    {:ok, [t]} = DashboardHost.Access.schedule_templates(nil)

    command =
      Loom.Schedule.create(t.definition, unique(), unique(), t.input,
        interval_ms: 600_000,
        start_at_unix_ms: System.system_time(:millisecond) + 3_600_000,
        misfire: :coalesce,
        misfire_grace_ms: 0,
        reason: "Test paused fixture"
      )

    {:ok, _} = Loom.create_schedule(DashboardHost.Loom, context(), command)
    command.schedule_id
  end

  defp new(view), do: view |> element("#schedule-new") |> render_click()

  defp preview(view, fields \\ %{}) do
    fields =
      Map.merge(state(view).fields, Map.merge(%{"reason" => "Reviewed schedule request"}, fields))

    view |> form("#schedule-form", schedule: fields) |> render_submit()
  end

  defp confirm(view), do: view |> element("#schedule-confirm") |> render_click()
  defp done(view), do: eventually(fn -> !state(view).busy && state(view).receipt != nil end)
  defp close(view), do: view |> element("#schedule-close") |> render_click()
  defp edit(view, selector), do: view |> element(selector) |> render_click()
  defp eventually(fun, n \\ 200)
  defp eventually(_, 0), do: flunk("schedule state did not arrive")

  defp eventually(fun, n) do
    if fun.(),
      do: :ok,
      else:
        (
          Process.sleep(20)
          eventually(fun, n - 1)
        )
  end

  defp refresh(view) do
    send(view.pid, :refresh)
    render(view)
  end

  defp block(view) do
    Application.put_env(:dashboard_host, :schedule_test_owner, {self(), view.pid})
    :sys.replace_state(view.pid, fn s -> put_in(s.socket.assigns.resolver, BlockingHost) end)
  end

  test "legacy opt-in, read-only capability and malformed catalogs fail closed" do
    assert Schedules.capabilities(LegacyHost, %{}) == []
    assert Schedules.capabilities(ReadHost, %{}) == [:read]
    assert Schedules.capabilities(BadHost, %{}) == []
    assert {:ok, [_]} = Schedules.templates(DashboardHost.Access, %{})

    for invalid <- [[%{}], [%{id: "bad"}], :bad] do
      Application.put_env(:dashboard_host, :schedule_templates, invalid)
      assert {:error, _} = Schedules.templates(DashboardHost.Access, %{})
    end
  end

  test "paused creation freezes a template and survives polling without dispatch" do
    view = open()
    new(view)
    assert has_element?(view, "label[for='schedule-grace'][hidden]")

    fields =
      Map.merge(state(view).fields, %{
        "reason" => "Keep my draft",
        "misfire" => "skip",
        "grace" => "5"
      })

    view |> form("#schedule-form", schedule: fields) |> render_change()

    render_change(view, "schedule_change", %{
      "schedule" => Map.put(fields, "_unused_template", "")
    })

    refresh(view)
    assert state(view).fields == fields
    refute has_element?(view, "label[for='schedule-grace'][hidden]")
    assert preview(view, %{"misfire" => "coalesce", "grace" => "5"}) =~ "Create paused schedule"
    command = state(view).command
    assert command.enabled == false
    assert command.misfire_grace_ms == 0

    assert {:error, %{code: :not_found}} =
             Loom.schedule(DashboardHost.Loom, context(), command.schedule_id)

    render_click(view, "schedule_change", %{"schedule" => %{"reason" => "forged"}})
    refresh(view)
    assert state(view).command == command
    confirm(view)
    done(view)
    assert snapshot(command.schedule_id).revision == 1
    assert snapshot(command.schedule_id).last_sequence == 0
    refute state(view).snapshot.enabled
  end

  test "local cron review retains its timezone and shows it after creation" do
    view = open()
    new(view)

    fields =
      Map.merge(state(view).fields, %{
        "cadence" => "cron",
        "timezone" => "Europe/Paris",
        "cron" => "30 2 * * *",
        "start" => "2099-10-25T00:00:00",
        "reason" => "Local calendar"
      })

    view |> form("#schedule-form", schedule: fields) |> render_change()
    assert preview(view, fields) =~ "Europe/Paris"
    command = state(view).command
    assert command.timezone == "Europe/Paris"
    assert command.cron == "30 2 * * *"
    confirm(view)
    done(view)
    assert snapshot(command.schedule_id).timezone == "Europe/Paris"
    assert render(view) =~ "Europe/Paris"
  end

  test "manual trigger while paused creates one workflow and saved links stay passive" do
    id = seed()
    view = open(%{"schedule" => id})
    edit(view, "#schedule-trigger")
    preview(view)
    command = state(view).command
    confirm(view)
    done(view)

    eventually(fn ->
      refresh(view)
      hd(state(view).history.occurrences).status == :accepted
    end)

    [occurrence] = state(view).history.occurrences
    assert occurrence.kind == :manual
    assert is_binary(occurrence.workflow_id)
    assert has_element?(view, "#schedule-history a", "View run")
    refute snapshot(id).enabled
    assert snapshot(id).revision == 1
    assert snapshot(id).last_sequence == 1
    reloaded = open(%{"schedule" => id, "schedule_request" => command.command_id})
    assert state(reloaded).receipt.command_id == command.command_id
    render_click(reloaded, "schedule_confirm", %{})
    render_click(reloaded, "schedule_retry", %{})
    refresh(reloaded)
    assert snapshot(id).last_sequence == 1
    refute has_element?(reloaded, "#schedule-confirm")
    refute has_element?(reloaded, "#schedule-retry")
  end

  test "resume and pause distinguish current state from historical receipts" do
    id = seed()
    view = open(%{"schedule" => id})
    edit(view, "#schedule-toggle")
    preview(view)
    confirm(view)
    done(view)
    receipt = state(view).receipt
    assert snapshot(id).enabled
    close(view)
    edit(view, "#schedule-toggle")
    preview(view)
    confirm(view)
    done(view)
    refute snapshot(id).enabled

    render_patch(
      view,
      Schedules.path("/loom", %{"schedule" => id, "schedule_request" => receipt.command_id})
    )

    assert state(view).receipt.enabled
    refute state(view).snapshot.enabled
    assert state(view).snapshot.revision == 3
  end

  test "stale reviewed revisions cannot resume a newer schedule" do
    id = seed()
    view = open(%{"schedule" => id})
    edit(view, "#schedule-toggle")
    preview(view)
    command = state(view).command

    {:ok, _} =
      Loom.set_schedule(
        DashboardHost.Loom,
        context(),
        Loom.Schedule.change(snapshot(id), unique(), false, "Concurrent operator")
      )

    refresh(view)
    assert state(view).command == command
    confirm(view)
    eventually(fn -> !state(view).busy end)
    assert render(view) =~ "Schedule changed after this preview"
    refute snapshot(id).enabled
    assert snapshot(id).revision == 2
  end

  test "invalid creation fields and forged browser commands never create a preview" do
    view = open()
    new(view)

    for fields <- [
          %{"interval" => "0"},
          %{"interval" => "1.5"},
          %{"interval" => "31536001"},
          %{"start" => "nonsense"},
          %{"template" => "unknown"},
          %{"misfire" => "bad"},
          %{"misfire" => "skip", "grace" => "60"},
          %{"reason" => "   "}
        ] do
      render_submit(view, "schedule_preview", %{
        "schedule" => Map.merge(Map.put(state(view).fields, "reason", "Valid reason"), fields)
      })

      assert state(view).command == nil
    end

    render_submit(view, "schedule_preview", %{
      "schedule" => %{"command_id" => "attacker", "reason" => "Forged"}
    })

    assert state(view).command == nil
    assert state(view).draft
  end

  test "template changes require a fresh preview" do
    view = open()
    new(view)
    preview(view)
    command = state(view).command
    {:ok, [template]} = DashboardHost.Access.schedule_templates(nil)

    Application.put_env(:dashboard_host, :schedule_templates, [
      %{template | input: %{"changed" => true}}
    ])

    confirm(view)
    refute state(view).busy
    assert render(view) =~ "approved template is no longer available"

    assert {:error, %{code: :not_found}} =
             Loom.schedule(DashboardHost.Loom, context(), command.schedule_id)
  end

  test "host and native revocation prevent dispatch; denied reads clear private drafts" do
    id = seed()

    for key <- [:allow_actions, :allow_native_actions] do
      view = open(%{"schedule" => id})
      edit(view, "#schedule-trigger")
      preview(view)
      Application.put_env(:dashboard_host, key, false)
      confirm(view)
      eventually(fn -> !state(view).busy end)
      assert snapshot(id).last_sequence == 0
      Application.delete_env(:dashboard_host, key)
    end

    view = open(%{"schedule" => id})
    edit(view, "#schedule-trigger")
    preview(view)
    Application.put_env(:dashboard_host, :allow_schedule_reads, false)
    refresh(view)
    assert state(view).command == nil
    assert state(view).snapshot == nil
    assert render(view) =~ "Schedule data unavailable"
  end

  test "read-only receipts survive while workflow links require separate read access" do
    id = seed()

    {:ok, receipt} =
      Loom.trigger_schedule(
        DashboardHost.Loom,
        context(),
        Loom.Schedule.trigger(snapshot(id), unique(), "Manual fixture")
      )

    Application.put_env(:dashboard_host, :allow_actions, false)
    Application.put_env(:dashboard_host, :allow_reads, false)
    view = open(%{"schedule" => id, "schedule_request" => receipt.command_id})
    assert state(view).receipt == receipt
    assert render(view) =~ "Run access is unavailable"
    refute has_element?(view, "#schedule-history a", "View run")
    close(view)
    refute has_element?(view, "#schedule-new")
    refute has_element?(view, "#schedule-trigger")
  end

  test "unknown URLs and workspace changes never submit or reveal another scope" do
    id = seed()
    view = open(%{"schedule" => id, "schedule_request" => "unknown"})
    assert render(view) =~ "Receipt not available"
    render_click(view, "schedule_retry", %{})
    assert snapshot(id).last_sequence == 0
    close(view)
    edit(view, "#schedule-trigger")
    preview(view)
    view |> form("#workspace-navigation", workspace: "review") |> render_change()
    assert state(view).command == nil
    assert state(view).snapshot == nil
    assert :sys.get_state(view.pid).socket.assigns.live_action == :schedules
    assert snapshot(id).last_sequence == 0
    render_patch(view, Schedules.path("/loom", %{"workspace" => "review", "schedule" => id}))
    assert state(view).snapshot == nil
  end

  test "worker rechecks authority and confirmations remain single-flight" do
    id = seed()
    view = open(%{"schedule" => id})
    edit(view, "#schedule-trigger")
    preview(view)
    block(view)
    confirm(view)
    assert_receive {:schedule_worker, worker, _}, 1000
    render_click(view, "schedule_confirm", %{})
    render_click(view, "schedule_retry", %{})
    refute_receive {:schedule_worker, _, _}, 50
    Application.put_env(:dashboard_host, :schedule_actions, [])
    send(worker, :continue)
    eventually(fn -> !state(view).busy end)
    assert snapshot(id).last_sequence == 0
  end

  test "uncertain worker loss permits only explicit identical retry" do
    id = seed()
    view = open(%{"schedule" => id})
    edit(view, "#schedule-trigger")
    preview(view)
    block(view)
    confirm(view)
    assert_receive {:schedule_worker, _, command}, 1000

    :sys.replace_state(view.pid, fn s ->
      %{s | socket: Phoenix.LiveView.cancel_async(s.socket, {:schedule, command.command_id})}
    end)

    eventually(fn -> state(view).uncertain end)
    assert snapshot(id).last_sequence == 0
    view |> element("#schedule-retry") |> render_click()
    assert_receive {:schedule_worker, worker, ^command}, 1000
    send(worker, :continue)
    done(view)
    assert snapshot(id).last_sequence == 1
  end

  test "leaving the workspace cancels the caller and ignores late results" do
    id = seed()
    view = open(%{"schedule" => id})
    edit(view, "#schedule-trigger")
    preview(view)
    block(view)
    confirm(view)
    assert_receive {:schedule_worker, worker, _}, 1000
    render_patch(view, "/loom/schedules?workspace=sandbox")
    send(worker, :continue)
    assert state(view).command == nil
    assert snapshot(id).last_sequence == 0
  end

  test "catalog and occurrence pagination preserve selection and frozen drafts" do
    ids = for _ <- 1..22, do: seed()
    id = hd(ids)
    view = open(%{"schedule" => id})
    assert state(view).catalog.has_more
    edit(view, "#schedule-trigger")
    preview(view)
    command = state(view).command
    view |> element("#schedules-next") |> render_click()
    assert state(view).command == command
    assert state(view).snapshot.schedule_id == id
    assert length(state(view).catalog.schedules) > 0
    render_click(view, "schedule_clear", %{})

    for _ <- 1..22 do
      {:ok, _} =
        Loom.trigger_schedule(
          DashboardHost.Loom,
          context(),
          Loom.Schedule.trigger(snapshot(id), unique(), "History fixture")
        )
    end

    refresh(view)
    assert state(view).after_sequence == 2
    assert length(state(view).history.occurrences) == 20
    view |> element("#schedule-history-older") |> render_click()
    assert state(view).after_sequence == 0
    assert hd(state(view).history.occurrences).sequence == 1
    refresh(view)
    assert state(view).after_sequence == 0
    assert state(view).history.has_more
  end

  test "another actor's receipt and a mismatched schedule link cannot be displayed" do
    id = seed()
    other = put_in(context().actor.id, "another-operator")
    {:ok, access} = DashboardHost.Access.resolve_target(%{"demo_user" => "operator"}, "studio")
    {:ok, revision, _} = DashboardHost.Administration.snapshot("studio")

    {:ok, _} =
      DashboardHost.Administration.command(access, :organization, %{
        command_id: unique(),
        expected_revision: revision,
        fields: %{
          "action" => "organization",
          "actor" => "another-operator",
          "role" => "operator",
          "reason" => "Receipt isolation fixture"
        }
      })

    {:ok, receipt} =
      Loom.set_schedule(
        DashboardHost.Loom,
        other,
        Loom.Schedule.change(snapshot(id), unique(), false, "Another actor")
      )

    view = open(%{"schedule" => id, "schedule_request" => receipt.command_id})
    assert state(view).receipt == nil

    {:ok, own} =
      Loom.set_schedule(
        DashboardHost.Loom,
        context(),
        Loom.Schedule.change(snapshot(id), unique(), false, "Own actor")
      )

    wrong = open(%{"schedule" => seed(), "schedule_request" => own.command_id})
    assert state(wrong).receipt == nil
    assert render(wrong) =~ "Schedule data unavailable"
  end
end
