# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.Access do
  @behaviour Loom.Dashboard
  @impl true
  def resolve(session), do: resolve_target(session, "studio")

  @impl true
  def navigation(%{"demo_user" => user}) when is_binary(user) do
    actor = if user == "operator", do: "demo-operator", else: user
    hidden = Application.get_env(:dashboard_host, :hidden_workspaces, [])

    targets =
      for id <- ~w(studio review sandbox),
          id not in hidden,
          {:ok, _, data} <- [DashboardHost.Administration.snapshot(id)],
          data["members"][actor] in ~w(owner operator viewer),
          do: %{id: id, label: data["label"]}

    case targets do
      [] -> {:error, :forbidden}
      [first | _] -> {:ok, %{default: first.id, targets: targets}}
    end
  end

  def navigation(_), do: {:error, :forbidden}

  @impl true
  def resolve_target(session, target) do
    with {:ok, navigation} <- navigation(session),
         %{label: title} <- Enum.find(navigation.targets, &(&1.id == target)) do
      instance = if target == "sandbox", do: DashboardHost.Sandbox, else: DashboardHost.Loom

      actor =
        if session["demo_user"] == "operator", do: "demo-operator", else: session["demo_user"]

      context = put_in(DashboardHost.Demo.context(), [:actor, :id], actor)
      context = if target == "review", do: put_in(context.scope.resource, "review"), else: context

      context =
        if target == "sandbox",
          do: put_in(context.actor.authority_ref, "fixture-sandbox-grant"),
          else: context

      {:ok, %{instance: instance, context: context, title: title, workspace: target}}
    else
      _ -> {:error, :forbidden}
    end
  end

  @impl true
  def administration(access, section), do: DashboardHost.Administration.catalog(access, section)
  @impl true
  def administration_command(access, section, command),
    do: DashboardHost.Administration.command(access, section, command)

  @impl true
  def attempt_inspection(access, target), do: DashboardHost.Inspection.fetch(access, target)

  @impl true
  def artifact_links(access, target) do
    DashboardHost.Artifacts.catalog(access, target)
  end

  @impl true
  def usage_receipt_links(access, target),
    do: DashboardHost.Artifacts.usage_catalog(access, target)

  @impl true
  def actions(_, _) do
    if Application.get_env(:dashboard_host, :allow_actions, true),
      do: [
        :approve,
        :reject,
        :cancel,
        :pause,
        :unpause,
        :rewind,
        :resolve_step,
        :reschedule_timer,
        :score_run,
        :answer,
        :reconcile,
        :cancel_effect,
        :resume,
        :retry,
        :schedule_retry,
        :cancel_retry
      ],
      else: []
  end

  @impl true
  def bulk_actions(_) do
    if Application.get_env(:dashboard_host, :allow_actions, true) and
         Application.get_env(:dashboard_host, :allow_bulk, true),
       do: [:cancel, :retry, :pause, :unpause],
       else: []
  end

  @impl true
  def capacity_actions(_) do
    if Application.get_env(:dashboard_host, :allow_actions, true) and
         Application.get_env(:dashboard_host, :allow_capacity_actions, true),
       do: [:set_capacity],
       else: []
  end

  @impl true
  def outstanding_capacity_actions(_) do
    if Application.get_env(:dashboard_host, :allow_actions, true) and
         Application.get_env(:dashboard_host, :allow_outstanding_capacity_actions, true),
       do: [:set_outstanding_capacity],
       else: []
  end

  @impl true
  def budget_actions(_) do
    if Application.get_env(:dashboard_host, :allow_actions, true) and
         Application.get_env(:dashboard_host, :allow_budget_actions, true),
       do: [:set_budget],
       else: []
  end

  @impl true
  def schedule_actions(_) do
    if Application.get_env(:dashboard_host, :allow_schedule_view, true) do
      if Application.get_env(:dashboard_host, :allow_actions, true),
        do: [
          :read
          | Application.get_env(:dashboard_host, :schedule_actions, [
              :create_schedule,
              :set_schedule,
              :trigger_schedule
            ])
        ],
        else: [:read]
    else
      []
    end
  end

  @impl true
  def schedule_templates(_) do
    definition = %{
      Loom.Testing.fixture()
      | name: "Recurring demo draft",
        steps: [hd(Loom.Testing.fixture().steps)]
    }

    {:ok,
     Application.get_env(:dashboard_host, :schedule_templates, [
       %{
         id: "demo-draft",
         label: "Demo draft · local fixture",
         definition: definition,
         input: %{"title" => "Recurring demo draft", "mode" => "complete", "delay_ms" => 0}
       }
     ])}
  end

  @impl true
  def authorize_action(action, access, command) do
    cond do
      not Application.get_env(:dashboard_host, :allow_actions, true) ->
        {:error, :forbidden}

      action in [:bulk_cancel, :bulk_retry, :bulk_select] and
          not Application.get_env(:dashboard_host, :allow_bulk, true) ->
        {:error, :forbidden}

      action == :set_capacity and
          not Application.get_env(:dashboard_host, :allow_capacity_actions, true) ->
        {:error, :forbidden}

      action == :set_outstanding_capacity and
          not Application.get_env(:dashboard_host, :allow_outstanding_capacity_actions, true) ->
        {:error, :forbidden}

      action == :set_budget and
          not Application.get_env(:dashboard_host, :allow_budget_actions, true) ->
        {:error, :forbidden}

      action in [:create_schedule, :set_schedule, :trigger_schedule] and
          action not in schedule_actions(access) ->
        {:error, :forbidden}

      Application.get_env(:dashboard_host, :receipt_failure, false) ->
        {:error, :unavailable}

      action in [
        :create_schedule,
        :set_schedule,
        :trigger_schedule,
        :set_outstanding_capacity,
        :set_budget,
        :set_capacity,
        :bulk_cancel,
        :bulk_retry,
        :bulk_select,
        :cancel,
        :pause,
        :unpause,
        :rewind,
        :resolve_step,
        :reschedule_timer,
        :score_run,
        :answer,
        :reconcile,
        :cancel_effect,
        :resume,
        :retry,
        :schedule_retry,
        :cancel_retry
      ] ->
        :ok

      action in [:approve, :reject] ->
        {:ok, DashboardHost.Policy.receipt(access.context, command)}

      true ->
        {:error, :forbidden}
    end
  end
end
