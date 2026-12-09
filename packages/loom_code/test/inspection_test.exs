# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.InspectionTest do
  use ExUnit.Case, async: true

  defmodule Fixture do
    def execute(envelope, _),
      do: Loom.Operation.result(envelope, :completed, envelope.input["workflow"])

    def authorize(_, _, _, _), do: :allow
  end

  setup do
    instance =
      start_supervised!(
        {Loom,
         id: "inspection-#{System.unique_integer([:positive])}",
         storage: Loom.Code.TestStorage.storage(),
         authorization: %{module: Fixture, options: %{}},
         operations: %{
           {"code.candidate", "2"} => %{module: Fixture, options: %{}, effect: :read_only}
         }}
      )

    context = %{
      schema_version: 1,
      scope: %{application: "test", tenant: "t", resource: "r"},
      actor: %{id: "reader", authority_ref: "test"}
    }

    %{instance: instance, context: context}
  end

  defp inspect_output(fixture, output) do
    definition =
      Loom.Workflow.new("Recorded evidence",
        definition_version: "1",
        policy_version: "1",
        limits: Loom.Testing.fixture().limits
      )
      |> Loom.Workflow.operation("candidate", "code.candidate", "2")

    key = "fixture-#{System.unique_integer([:positive])}"

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        fixture.instance,
        fixture.context,
        Loom.Workflow.submission(definition, key, key, output)
      )

    {:ok, %{steps: [step]}} =
      Loom.Testing.await_status(fixture.instance, fixture.context, id, :completed)

    target = %{workflow_id: id, step_id: "candidate", attempt_id: hd(step.attempts).attempt_id}
    Loom.Code.Inspection.fetch(fixture.instance, fixture.context, target)
  end

  test "legacy validation stays readable without inventing evaluator provenance", fixture do
    {:ok, report} =
      inspect_output(fixture, %{
        "tree" => String.duplicate("a", 40),
        "validation" => %{"checks" => [%{"passed" => true}]}
      })

    panel = Enum.find(report.panels, &(&1.id == "code-checks"))
    assert panel.provenance == nil
    assert hd(panel.items).status == :passed
  end

  test "validation bound to another recorded tree is unavailable", fixture do
    assert {:error, :unavailable} =
             inspect_output(fixture, %{
               "tree" => String.duplicate("b", 40),
               "validation" => %{
                 "checks" => [%{"passed" => true}],
                 "provenance" => %{"subject_digest" => String.duplicate("a", 40)}
               }
             })
  end

  test "historical environment is projected verbatim and missing environment stays unknown",
       fixture do
    tree = String.duplicate("a", 40)

    inventory = [
      %{
        "kind" => "tool",
        "name" => "Git",
        "version" => "historical-version",
        "source" => "observed"
      }
    ]

    provenance = %{
      "evaluator" => "Recorded check",
      "version" => "1",
      "subject_label" => "Tree",
      "subject_digest" => tree,
      "source_attempt_id" => "original",
      "recorded_at_unix_ms" => 0
    }

    for {recorded, expected} <- [
          {Map.put(provenance, "environment", inventory), inventory},
          {provenance, nil}
        ] do
      {:ok, report} =
        inspect_output(fixture, %{
          "tree" => tree,
          "validation" => %{"checks" => [%{"passed" => true}], "provenance" => recorded}
        })

      assert Enum.find(report.panels, &(&1.id == "code-checks")).provenance.environment ==
               expected
    end
  end
end
