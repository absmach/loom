# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.RunNavigation do
  @moduledoc false

  # Return destinations are always constructed from the configured local base.
  # Layout fields are allowlisted; command/receipt parameters never travel.
  @collection %{
    "workspace" => 64,
    "view" => 16,
    "columns" => 128,
    "from" => 32,
    "to" => 32,
    "q" => 256,
    "status" => 32,
    "after" => 256,
    "cursor" => 1024,
    "usage_cursor" => 1024
  }
  @presentation ~w(return_session session_namespace session_id session_cursor sessions_cursor measurement_cursor return_inbox issue_kind attention_cursor tab pane wait history execution_view timeline_cursor timeline_zoom log_q activity_q activity_level activity_paused)

  def tabs,
    do: [
      {"execution", "Execution"},
      {"logs", "Logs"},
      {"output", "Output"},
      {"decisions", "Decisions"},
      {"usage", "Usage"}
    ]

  def selected(params, step, evidence) do
    keep(
      params,
      ~w(step attempt span decision approval_after event_after compare_step compare_attempt)
    )
    |> Map.put("step", step.id)
    |> Map.put(
      "attempt",
      if(evidence && not present?(params["wait"]),
        do: evidence.attempt_id,
        else: params["attempt"]
      )
    )
  end

  # Fragments never choose a route or identity, only a known local evidence panel.
  def fragment_tab(fragment) when is_binary(fragment) and byte_size(fragment) <= 256 do
    cond do
      String.starts_with?(fragment, [
        "#attempt-inspection",
        "#attempt-artifacts",
        "#inspection-",
        "#evaluation-",
        "#comparison-"
      ]) ->
        "output"

      String.starts_with?(fragment, ["#live-activity", "#captured-logs", "#activity-"]) ->
        "logs"

      String.starts_with?(fragment, [
        "#workflow-token-usage",
        "#attempt-token-report",
        "#attempt-host-report",
        "#model-activity",
        "#token-usage",
        "#operation-budget",
        "#usage-settlements",
        "#selected-usage",
        "#measurement-contributors"
      ]) ->
        "usage"

      String.starts_with?(fragment, ["#approval-", "#candidate-evidence"]) ->
        "decisions"

      String.starts_with?(fragment, "#event-") ->
        "execution"

      String.starts_with?(fragment, [
        "#attempt-evidence",
        "#step-inspector",
        "#workflow-graph",
        "#repair-policy"
      ]) ->
        "execution"

      true ->
        nil
    end
  end

  def fragment_tab(_), do: nil

  def from_list(params) do
    params
    |> bounded_collection()
    |> Map.new(fn {key, value} -> {"list_" <> key, value} end)
    |> Map.merge(Map.take(params, ["workspace"]))
  end

  def context(params) do
    saved =
      for key <- Map.keys(@collection),
          Map.has_key?(params, "list_" <> key),
          into: %{},
          do: {key, params["list_" <> key]}

    # A copied context must never restore a cohort under a different workspace.
    if Map.get(saved, "workspace") == Map.get(params, "workspace") do
      saved |> bounded_collection() |> Map.new(fn {key, value} -> {"list_" <> key, value} end)
    else
      %{}
    end
  end

  def to_list(params) do
    params
    |> context()
    |> Map.new(fn {"list_" <> key, value} -> {key, value} end)
    |> Map.merge(Map.take(params, ["workspace"]))
  end

  def keep(params, selection) do
    Map.merge(
      context(params),
      Map.take(params, Enum.uniq(["workspace" | @presentation ++ selection]))
    )
  end

  def tab(params) do
    case Map.fetch(params, "tab") do
      {:ok, value} when value in ~w(execution logs output decisions usage) ->
        value

      {:ok, _} ->
        "execution"

      :error ->
        cond do
          present?(params["decision"]) or present?(params["approval_after"]) ->
            "decisions"

          present?(params["log_q"]) or present?(params["activity_q"]) or
            present?(params["activity_level"]) or params["activity_paused"] == "1" ->
            "logs"

          present?(params["compare_attempt"]) ->
            "output"

          present?(params["event_after"]) ->
            "execution"

          true ->
            "execution"
        end
    end
  end

  def same_target?(pending, assigns) do
    run = assigns.run
    step = assigns.selected
    evidence = assigns.evidence

    not is_nil(run) and not is_nil(step) and not is_nil(assigns.access) and
      Loom.Dashboard.Actions.identity(assigns.access) == pending.binding and
      run.workflow_id == pending.command.workflow_id and step.id == pending.step_id and
      (not Map.has_key?(pending.command, :attempt_id) or
         (not is_nil(evidence) and evidence.attempt_id == pending.command.attempt_id))
  end

  defp bounded_collection(params) do
    Enum.reduce(@collection, %{}, fn {key, limit}, acc ->
      case Map.fetch(params, key) do
        {:ok, nil} when key == "workspace" ->
          acc

        {:ok, value} when is_binary(value) and byte_size(value) <= limit ->
          Map.put(acc, key, value)

        # Do not turn a truncated opaque cursor or selector into another identity.
        {:ok, _} when key in ["workspace", "cursor", "after"] ->
          Map.put(acc, key, "invalid!")

        _ ->
          acc
      end
    end)
  end

  defp present?(value), do: is_binary(value) and value != ""
end
