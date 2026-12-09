# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomService.Dashboard.Access do
  @moduledoc """
  What the signed-in person sees and may do in the dashboard. The engine asks
  `Loom.Server.Service.Policy` again for every read and command; this offers the same.
  """
  @behaviour Loom.Dashboard
  alias Loom.Server.{LiveFolder, Service, Users}
  alias LoomService.Dashboard

  # The dashboard's actions on a run, and what the policy calls them.
  @run_actions [
    approve: :gate_decision,
    reject: :gate_decision,
    cancel: :cancel,
    pause: :pause,
    unpause: :unpause,
    rewind: :retry,
    resolve_step: :resolve_step,
    reschedule_timer: :reschedule_timer,
    score_run: :score_run,
    answer: :answer,
    reconcile: :reconcile,
    cancel_effect: :cancel_effect,
    resume: :resume,
    retry: :retry,
    schedule_retry: :schedule_retry,
    cancel_retry: :cancel_retry
  ]
  @bulk [bulk_cancel: :bulk_cancel, bulk_retry: :bulk_retry, bulk_select: :bulk_select]
  @schedules [set_schedule: :manage_schedules, trigger_schedule: :trigger_schedule]
  @server [
    set_capacity: :manage_capacity,
    set_outstanding_capacity: :manage_outstanding_capacity,
    set_budget: :manage_budget
  ]
  @actions Map.new(@run_actions ++ @bulk ++ @schedules ++ @server)

  @impl true
  def resolve(session) do
    %{instance: instance, users: users, title: title} = Dashboard.config()

    case Users.session(users, session["user"]) do
      {:ok, user, _} ->
        {:ok,
         %{
           instance: instance,
           context: context(user),
           title: title,
           user: Map.delete(user, :token)
         }}

      :error ->
        {:error, {:sign_in, "/sign-in"}}
    end
  end

  @doc "The engine's context for a user."
  def context(user), do: Service.context(user.kind, user.name)

  @doc "Whether the user may do `action`, named as the policy names it."
  def may?(user, action), do: Service.Policy.allowed?(user.kind, action)

  @impl true
  def actions(access, _), do: offered(access, @run_actions)

  @impl true
  def bulk_actions(%{user: user}),
    do: if(may?(user, :bulk_cancel), do: [:cancel, :retry, :pause, :unpause], else: [])

  @impl true
  def capacity_actions(access), do: offered(access, Keyword.take(@server, [:set_capacity]))

  @impl true
  def outstanding_capacity_actions(access),
    do: offered(access, Keyword.take(@server, [:set_outstanding_capacity]))

  @impl true
  def budget_actions(access), do: offered(access, Keyword.take(@server, [:set_budget]))

  @impl true
  def schedule_actions(access), do: [:read | offered(access, @schedules)]

  defp offered(%{user: user}, actions),
    do: for({action, native} <- actions, may?(user, native), do: action)

  @impl true
  def authorize_action(action, %{user: user}, command) do
    native = @actions[action]

    cond do
      native == nil or not may?(user, native) -> {:error, :forbidden}
      # The engine records the decision with the person's name; this names the command.
      action in [:approve, :reject] -> {:ok, "dashboard:" <> command.command_id}
      true -> :ok
    end
  end

  @impl true
  def administration(%{instance: instance} = access, :settings) do
    with {:ok, deployed} <- Loom.Deployments.list(instance, access.context) do
      entry = fn id, label, details ->
        %{id: id, label: label, details: for({k, v} <- details, do: %{label: k, value: v})}
      end

      {:ok,
       %{
         entries: [
           entry.("workflows", "Workflows", [
             {"Deployed versions", "#{length(deployed.workflows)}"},
             {"Operations", "#{length(deployed.operations)}"}
             | folder(LiveFolder.status(instance))
           ]),
           entry.("server", "Server", [
             {"Loom version", to_string(Application.spec(:loom_service, :vsn))},
             {"Instance", deployed.instance_id}
           ])
         ]
       }}
    end
  end

  # Operators see everyone; others see themselves.
  def administration(%{user: user}, :organization) do
    with {:ok, users, problems} <- Users.read(Dashboard.config().users) do
      visible =
        if user.role == "operator", do: users, else: Enum.filter(users, &(&1.name == user.name))

      entries =
        for %{name: name, role: role} <- Enum.uniq_by(visible, & &1.name),
            do: %{id: name, label: name, status: String.capitalize(role), details: []}

      if problems != [], do: log(problems)
      {:ok, %{entries: Enum.take(entries, 100)}}
    end
  end

  def administration(_, :webhooks), do: {:ok, %{entries: []}}

  @doc false
  def log(problems) do
    require Logger
    Logger.error("The users file has lines that admit nobody: " <> Enum.join(problems, "; "))
  end

  defp folder(nil), do: []

  defp folder(%{status: :deployed, restart_needed: []}), do: [{"Workflows folder", "Deployed"}]

  defp folder(%{status: :deployed, restart_needed: keys}),
    do: [{"Workflows folder", "Deployed; restart the server for #{Enum.join(keys, ", ")}"}]

  defp folder(%{status: :refused, problems: problems}) do
    [
      {"Workflows folder",
       String.slice(
         "Not deployed, what was there before stays. " <> Enum.join(problems, " "),
         0,
         500
       )}
    ]
  end
end
