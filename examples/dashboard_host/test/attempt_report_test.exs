# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.AttemptReportTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint

  test "generic host attribution and corrected usage refresh, reconnect and obey current authority" do
    {:ok, %{workflow_id: id}} = DashboardHost.Demo.submit("Host report", "wait", 0)
    context = DashboardHost.Demo.context()

    {:ok, %{steps: [draft | _]}} =
      Loom.Testing.await_status(DashboardHost.Loom, context, id, :waiting_for_approval)

    attempt = hd(draft.attempts).attempt_id

    command = %{
      schema_version: 1,
      workflow_id: id,
      step_id: "draft",
      attempt_id: attempt,
      command_id: "host-report",
      expected_revision: 0,
      reason: "Delayed deployer report",
      attribution: %{
        status: :reported,
        identities: [%{kind: "model", name: "<independent-agent-model>", source: "Test deployer"}]
      },
      measurements: %{
        schema_version: 1,
        status: :reported,
        counters: [%{name: "input_tokens", unit: "tokens", value: 20}]
      }
    }

    {:ok, %{revision: 1}} = Loom.report_attempt(DashboardHost.Loom, context, command)
    path = "/loom/runs/#{id}?step=draft"
    {:ok, view, html} = live(build_conn(), path)
    assert html =~ "&lt;independent-agent-model&gt;"
    assert has_element?(view, "#attempt-host-report", "Test deployer")
    assert has_element?(view, "#attempt-token-report", "20")

    correction =
      %{
        command
        | command_id: "correction",
          expected_revision: 1,
          reason: "Removed duplicate tokens",
          measurements: %{
            command.measurements
            | counters: [%{name: "input_tokens", unit: "tokens", value: 15}]
          }
      }
      |> Map.delete(:attribution)

    {:ok, %{revision: 2}} = Loom.report_attempt(DashboardHost.Loom, context, correction)
    send(view.pid, :refresh)
    assert has_element?(view, "#attempt-token-report", "15")

    assert has_element?(
             view,
             "[data-report-revision='2']",
             "input_tokens: 20 tokens → input_tokens: 15 tokens"
           )

    assert has_element?(view, "#attempt-host-report", "Test deployer")
    GenServer.stop(view.pid, :normal)
    {:ok, reconnected, _} = live(build_conn(), path)
    assert has_element?(reconnected, "#attempt-host-report", "Removed duplicate tokens")
    Application.put_env(:dashboard_host, :allow_native_actions, false)

    on_exit(fn ->
      Application.delete_env(:dashboard_host, :allow_native_actions)
      Application.delete_env(:dashboard_host, :allow_reads)
    end)

    assert {:error, %{code: :forbidden}} =
             Loom.report_attempt(DashboardHost.Loom, context, correction)

    Application.put_env(:dashboard_host, :allow_reads, false)
    send(reconnected.pid, :refresh)
    refute has_element?(reconnected, "#attempt-host-report")
  end
end
