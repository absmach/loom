# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.Workflow do
  @moduledoc "A finite coding DAG. Repairs are explicit steps, with a host-selected bound."
  @stages ~w(workspace plan code validate review candidate publish)

  def operations(config) do
    Map.new(@stages, fn stage ->
      {{"code." <> stage, "2"},
       %{
         module: Loom.Code.Operation,
         options: Map.put(config, :stage, stage),
         effect: :uncertain_mutation
       }}
    end)
  end

  def definition(options \\ []) do
    rounds = Keyword.get(options, :max_rounds, 2)
    unless rounds in 1..5, do: raise(ArgumentError, "max_rounds must be between 1 and 5")

    workflow =
      Loom.Workflow.new("loom-code",
        definition_version: "2",
        policy_version: "2",
        limits: %{
          max_steps: 32,
          max_attempts: 1,
          max_duration_ms: Keyword.get(options, :max_duration_ms, 3_600_000),
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> step("workspace", "workspace", [])
      |> step("plan", "plan", ["workspace"])

    {workflow, last} =
      Enum.reduce(1..rounds, {workflow, "plan"}, fn round, {workflow, previous} ->
        suffix = Integer.to_string(round)
        code = "code-" <> suffix
        validation = "validate-" <> suffix
        review = "review-" <> suffix

        repair =
          if round > 1,
            do: [
              repair: %{
                group_id: "code-repair",
                evidence_step: previous,
                max_repairs: rounds - 1,
                max_no_progress: 1
              }
            ],
            else: []

        {workflow
         |> step(code, "code", [previous], repair)
         |> step(validation, "validate", [code])
         |> step(review, "review", [validation]), review}
      end)

    workflow
    |> step("candidate", "candidate", [last])
    |> Loom.Workflow.gate("approval", "code.publish", dependencies: ["candidate"])
    |> step("publish", "publish", ["candidate", "approval"])
  end

  defp step(workflow, id, stage, dependencies, options \\ []) do
    Loom.Workflow.operation(
      workflow,
      id,
      "code." <> stage,
      "2",
      [dependencies: dependencies] ++ options
    )
  end
end
