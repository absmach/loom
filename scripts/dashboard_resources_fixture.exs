# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Synthetic resource reports only in this disposable fixture, never in previews.
"1" = System.fetch_env!("LOOM_PG_DASHBOARD_TEST")
"true" = System.fetch_env!("LOOM_DEMO_SEED")
context = DashboardHost.Demo.context()

run =
  Enum.reduce_while(1..200, nil, fn _, _ ->
    case Loom.list(DashboardHost.Loom, context, search: "Product brief") do
      {:ok, %{workflows: [r | _]}} ->
        {:halt, r}

      _ ->
        Process.sleep(50)
        {:cont, nil}
    end
  end)

{:ok, run} =
  Loom.Testing.await_status(DashboardHost.Loom, context, run.workflow_id, :waiting_for_approval)

step = Enum.find(run.steps, &(&1.id == "draft"))
attempt = List.last(step.attempts)
now = System.system_time(:millisecond)

row = %{
  scope: context.scope,
  provider: "Synthetic Airlock fixture",
  sandbox_id: "fixture-stale-box",
  workflow_id: run.workflow_id,
  step_id: step.id,
  attempt_id: attempt.attempt_id,
  state: :stopped,
  cleanup: :requested,
  observed_at_unix_ms: now - 60_000
}

Application.put_env(:dashboard_host, :sandbox_observations, [
  row,
  %{row | sandbox_id: "fixture-unknown-box"} |> Map.delete(:observed_at_unix_ms)
])

File.write!(System.fetch_env!("LOOM_RESOURCES_READY"), "ready")
