# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.ClientTest do
  use ExUnit.Case, async: true
  alias Loom.Client.{Commands, SSE}

  test "builders preserve reviewed evidence and explicit command IDs" do
    snapshot = %{
      "revision" => 7,
      "workflow_id" => "run",
      "steps" => [
        %{
          "id" => "gate",
          "status" => "waiting_gate",
          "gate" => %{
            "gate_id" => "g",
            "candidate_digest" => "candidate",
            "evidence_digest" => "evidence",
            "policy_version" => "1"
          }
        }
      ]
    }

    assert {:ok, decision} =
             Commands.decide_gate(snapshot, "gate", "approve", :approve, "receipt")

    assert decision["expected_revision"] == 7 and decision["candidate_digest"] == "candidate"

    assert {:error, %{reason: :gate_not_waiting}} =
             Commands.decide_gate(snapshot, "absent", "approve", :approve, "receipt")

    assert Commands.budget(snapshot, "disable", nil, "reviewed")["budget_microunits"] == nil

    assert Commands.bulk_cancel([snapshot], "batch", "reviewed")["targets"] == [
             %{"workflow_id" => "run", "expected_revision" => 7}
           ]

    assert {:error, %{reason: :usage_unknown}} =
             Commands.correct_usage(
               snapshot,
               %{"budget" => %{"usage_microunits" => nil}},
               "correct",
               0,
               "receipt",
               "reviewed"
             )

    report =
      Commands.report_attempt(%{"attempt_report" => %{"revision" => 2}}, "report", "reviewed", %{
        "expected_revision" => 9,
        "command_id" => "wrong"
      })

    assert report["expected_revision"] == 2 and report["command_id"] == "report"
  end

  test "SSE rejects incomplete, ambiguous and nonmonotonic pages" do
    metadata =
      "event: loom_page\ndata: {\"schema_version\":1,\"next_cursor\":2,\"has_more\":false}\n\n"

    first = "id: 1\nevent: test\ndata: {\"type\":\"test\",\"sequence\":1}\n\n"
    second = "id: 2\nevent: test\ndata: {\"type\":\"test\",\"sequence\":2}\n\n"

    assert {:ok, %{"next_cursor" => 2, "events" => [_, _]}} =
             SSE.decode(first <> second <> metadata, :events, 0, 2)

    for bytes <- [
          first,
          metadata <> first,
          second <> first <> metadata,
          first <> first <> metadata,
          String.replace(first, "id: 1", "id: 1\nid: 2") <> metadata,
          first <> String.trim_trailing(metadata),
          <<255>>
        ] do
      assert {:error, %{reason: :invalid_response}} = SSE.decode(bytes, :events, 0, 2)
    end

    assert {:error, _} = SSE.decode(first <> second <> metadata, :events, 0, 1)
    assert {:error, _} = SSE.decode(first <> metadata, :events, 2, 2)
  end
end
