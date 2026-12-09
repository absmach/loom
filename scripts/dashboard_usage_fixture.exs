# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Disposable browser qualification only; never loaded by the persistent preview.
"1" = System.fetch_env!("LOOM_PG_DASHBOARD_TEST")
"true" = System.fetch_env!("LOOM_DEMO_SEED")
{:ok, access} = DashboardHost.Access.resolve_target(%{"demo_user" => "operator"}, "review")
# Application seeding completes asynchronously. Wait for the named review fixture.
run =
  Enum.reduce_while(1..200, nil, fn _, _ ->
    case Loom.list(access.instance, access.context, search: "Review queue") do
      {:ok, %{workflows: [run]}} ->
        {:halt, run}

      _ ->
        Process.sleep(50)
        {:cont, nil}
    end
  end)

{:ok, run} =
  Loom.Testing.await_status(
    access.instance,
    access.context,
    run.workflow_id,
    :waiting_for_approval
  )

step = Enum.find(run.steps, &(&1.id == "draft"))
attempt = List.last(step.attempts)

{:ok, command} =
  Loom.Workflow.usage_correction(
    run,
    step.id,
    attempt.attempt_id,
    "ux07-browser-correction",
    3,
    "private-ux07-correction-proof",
    "Synthetic accounting correction · no provider"
  )

{:ok, _} = Loom.correct_usage(access.instance, access.context, command)
File.write!(System.fetch_env!("LOOM_USAGE_READY"), "ready")
