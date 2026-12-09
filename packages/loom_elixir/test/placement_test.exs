# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomPlacementTest do
  use ExUnit.Case, async: true

  @limits %{
    max_steps: 2,
    max_attempts: 1,
    max_duration_ms: 60_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  defp definition(step_options, options \\ []) do
    Loom.Workflow.new(
      "placed",
      [definition_version: "1", policy_version: "1", limits: @limits] ++ options
    )
    |> Loom.Workflow.operation("a", "op.a", "1", step_options)
  end

  test "placement labels and sticky modes are validated with the definition" do
    assert {:ok, _} =
             Loom.Workflow.validate(
               definition([placement: %{require: %{"gpu" => "a100"}, prefer: %{"zone" => "a"}}],
                 sticky: :soft
               )
             )

    for {placement, reason} <- [
          {%{}, :placement_required},
          {%{require: %{"gpu" => 1}}, :invalid_labels},
          {%{prefer: %{"" => "x"}}, :invalid_labels},
          {%{require: Map.new(1..17, &{"k#{&1}", "v"})}, :invalid_labels}
        ] do
      assert {:error, %{reason: ^reason}} =
               Loom.Workflow.validate(definition(placement: placement))
    end

    assert {:error, _} = Loom.Workflow.validate(definition([], sticky: :always))
  end
end
