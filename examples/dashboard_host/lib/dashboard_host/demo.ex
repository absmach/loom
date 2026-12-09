# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.Demo do
  def context do
    %{
      schema_version: 1,
      scope: %{application: "dashboard-demo", tenant: "demo", resource: "workspace"},
      actor: %{id: "demo-operator", authority_ref: "fixture-grant"}
    }
  end

  def submit(title, mode \\ "wait", delay \\ 0, admission_policy \\ :fail, session \\ nil) do
    definition = definition(title, mode, admission_policy)

    id =
      "demo-" <>
        Integer.to_string(System.os_time(:microsecond)) <>
        "-" <> Integer.to_string(System.unique_integer([:positive]))

    command =
      Loom.Workflow.submission(definition, id, id, %{
        "title" => title,
        "mode" => mode,
        "delay_ms" => delay
      })

    command = if session, do: Map.put(command, :session, session), else: command
    Loom.submit(DashboardHost.Loom, context(), command)
  end

  def definition(title, mode, admission_policy) do
    definition =
      Loom.Testing.fixture()
      |> Map.put(:name, title)
      |> put_in([:limits, :max_duration_ms], 3_600_000)
      |> put_in([:limits, :max_cost_microunits], 1000)

    definition =
      if mode in ["uncertain", "external", "remote", "remote_lost", "usage_late", "retryable"] do
        update_in(definition, [:steps], fn steps ->
          Enum.map(steps, fn
            %{id: "draft"} = step ->
              %{
                step
                | operation:
                    if(mode in ["remote", "remote_lost"],
                      do: "fixture.remote",
                      else: "fixture.effect"
                    )
              }

            step ->
              step
          end)
        end)
      else
        definition
      end

    definition =
      if String.starts_with?(mode, "repair_"),
        do: DashboardHost.RepairOperation.definition(title),
        else: definition

    definition = Map.put(definition, :admission_policy, admission_policy)

    definition
  end

  def launch(title, mode, delay, session \\ nil) do
    # Interactive samples pause for operator review if admission is denied.
    {:ok, %{workflow_id: id}} = submit(title, mode, delay, :suspend, session)

    Task.Supervisor.start_child(DashboardHost.Fixtures, fn ->
      if mode == "stream", do: report_sample(id)

      if mode in ["complete", "reject"] do
        {:ok, snapshot} =
          Loom.Testing.await_status(DashboardHost.Loom, context(), id, :waiting_for_approval,
            timeout: 90_000
          )

        {:ok, command} =
          Loom.Workflow.decision(
            snapshot,
            "accept",
            "host-decision",
            if(mode == "complete", do: :approve, else: :reject),
            "fixture-receipt"
          )

        command = %{command | receipt_ref: DashboardHost.Policy.receipt(context(), command)}
        {:ok, _} = Loom.decide_gate(DashboardHost.Loom, context(), command)
      end
    end)

    id
  end

  # Manual sample only. Demonstrates deployer reporting after execution has ended;
  # no provider calls or automatic schedule are involved.
  defp report_sample(id) do
    {:ok, %{steps: [draft | _]}} =
      Loom.Testing.await_status(DashboardHost.Loom, context(), id, :waiting_for_approval,
        timeout: 90_000
      )

    attempt = hd(draft.attempts).attempt_id
    {:ok, evidence} = Loom.attempt(DashboardHost.Loom, context(), id, "draft", attempt)

    command = %{
      schema_version: 1,
      workflow_id: id,
      step_id: "draft",
      attempt_id: attempt,
      command_id: "sample-attribution",
      expected_revision: 0,
      reason: "Host attribution after completion",
      attribution: %{
        status: :reported,
        identities: [
          %{kind: "model", name: "Synthetic drafter · no LLM", source: "Sample deployer"},
          %{kind: "model", name: "Synthetic helper · no LLM", source: "Sample deployer"}
        ]
      }
    }

    {:ok, _} = Loom.report_attempt(DashboardHost.Loom, context(), command)

    counters =
      Enum.map(evidence.measurements.counters, fn
        %{name: "input_tokens"} = counter -> %{counter | value: 125}
        counter -> counter
      end)

    correction =
      command
      |> Map.delete(:attribution)
      |> Map.merge(%{
        command_id: "sample-correction",
        expected_revision: 1,
        reason: "Fixture correction: two delayed input tokens",
        measurements: %{schema_version: 1, status: :reported, counters: counters}
      })

    {:ok, _} = Loom.report_attempt(DashboardHost.Loom, context(), correction)
  end

  def seed_navigation do
    for {target, title} <- [
          {"review", "Review queue · Workspace isolation"},
          {"sandbox", "Sandbox draft · Separate instance"}
        ] do
      {:ok, access} = DashboardHost.Access.resolve_target(%{"demo_user" => "operator"}, target)

      case Loom.list(access.instance, access.context, limit: 1) do
        {:ok, %{workflows: []}} ->
          definition =
            Loom.Testing.fixture()
            |> Map.put(:name, title)
            |> put_in([:limits, :max_duration_ms], 3_600_000)

          command =
            Loom.Workflow.submission(definition, "navigation-fixture", "navigation-fixture", %{
              "title" => title,
              "mode" => "wait",
              "delay_ms" => 0
            })

          {:ok, _} = Loom.submit(access.instance, access.context, command)

        _ ->
          :ok
      end
    end
  end

  def seed do
    case Loom.list(DashboardHost.Loom, context(), limit: 1) do
      {:ok, %{workflows: []}} ->
        session = %{namespace: "demo.conversation", id: "september-launch"}
        launch("Release notes · September", "complete", 0, session)
        launch("Product brief · Studio", "wait", 500, session)
        launch("Technical guide · Getting started", "wait", 1500)
        launch("Campaign draft · Autumn launch", "fail", 500)
        launch("Research summary · Agent workflows", "complete", 3000)
        launch("Documentation · Integration guide", "reject", 1000)
        launch("Recovered draft · Outcome check", "uncertain", 0)
        launch("Repair guard · Repeated candidate", "repair_repeat", 0)
        launch("Repair guard · No progress", "repair_stalled", 0)
        launch("Repair guard · Already satisfied", "repair_satisfied", 0)
        launch("Retryable draft · Verified retry", "retryable", 0)
        launch("Bulk retry · First draft", "retryable", 0)
        launch("Bulk retry · Second draft", "retryable", 0)
        launch("External draft · Stop work", "external", 0)
        launch("Remote draft · Submitted work", "remote", 0)

        if Application.get_env(:dashboard_host, :budget_microunits),
          do: launch("Usage report · Pending receipt", "usage_late", 0)

      _ ->
        :ok
    end
  end
end
