# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.ScheduleOverlapTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias Loom.Dashboard.{ScheduleComponents, Schedules}

  defp page(state),
    do:
      render_component(&ScheduleComponents.page/1,
        state: Map.merge(Schedules.empty(), state),
        base: "/loom",
        params: %{}
      )

  test "the create form offers every overlap policy and keeps the chosen one" do
    html =
      page(%{
        capabilities: [:read, :create_schedule],
        action: :create_schedule,
        draft: %{instance_id: "i", templates: [%{id: "t", label: "Nightly report"}]},
        fields: %{
          "template" => "t",
          "interval" => "60",
          "cadence" => "interval",
          "cron" => "0 */2 * * *",
          "timezone" => "UTC",
          "start" => "2099-01-01T00:00",
          "misfire" => "coalesce",
          "overlap" => "buffer_one",
          "grace" => "0",
          "reason" => ""
        }
      })

    assert html =~ ~s(id="schedule-overlap")

    for {value, _} <- ScheduleComponents.overlap_choices(),
        do: assert(html =~ ~s(value="#{value}"))

    assert html =~
             ~r/<option[^>]*value="buffer_one"[^>]*selected|<option[^>]*selected[^>]*value="buffer_one"/
  end

  test "policies read as plain statements" do
    assert ScheduleComponents.overlap(:allow) == "Start every due slot"
    assert ScheduleComponents.overlap(:cancel_other) =~ "Cancel the previous run"
    assert ScheduleComponents.overlap(:buffer_one) =~ "until the previous run finishes"
  end
end
