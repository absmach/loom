# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.RepairOperation do
  @moduledoc false
  @behaviour Loom.Operation

  def definition(title) do
    base = Loom.Testing.fixture()

    workflow = %{
      base
      | name: title,
        steps: [],
        limits: %{base.limits | max_steps: 16, max_duration_ms: 3_600_000}
    }

    workflow =
      Enum.reduce(1..2, workflow, fn n, w ->
        assess = "assess-#{n}"
        repair = "repair-#{n}"
        deps = if n == 1, do: [], else: ["repair-#{n - 1}"]

        w
        |> Loom.Workflow.operation(assess, "fixture.repair_assess", "1",
          dependencies: deps,
          input: %{"round" => n}
        )
        |> Loom.Workflow.operation(repair, "fixture.repair_apply", "1",
          dependencies: [assess],
          repair: %{
            group_id: "draft-repair",
            evidence_step: assess,
            max_repairs: 3,
            max_no_progress: 1
          }
        )
      end)

    Loom.Workflow.gate(workflow, "accept", "fixture.accept", dependencies: ["repair-2"])
  end

  @impl true
  def execute(envelope, _) do
    if envelope.operation == "fixture.repair_assess" and envelope.input["step"]["round"] == 2 and
         envelope.input["workflow"]["mode"] == "repair_pause",
       do: Process.sleep(60_000)

    evidence(envelope)
  end

  @impl true
  def inspect(envelope, _), do: evidence(envelope)

  def evidence(envelope) do
    mode = envelope.input["workflow"]["mode"]
    round = envelope.input["step"]["round"] || 0

    options =
      if envelope.operation == "fixture.repair_assess" do
        candidate =
          if mode in ["repair_stalled", "repair_progress"] and round == 2,
            do: "draft-b",
            else: "draft-a"

        progress = if mode == "repair_progress" and round == 2, do: "improved", else: "unresolved"

        [
          progress: %{
            candidate_digest: fingerprint(candidate),
            progress_digest: fingerprint(progress),
            decision: if(mode == "repair_satisfied", do: :satisfied, else: :repair)
          }
        ]
      else
        []
      end

    result =
      Loom.Operation.result(
        envelope,
        :completed,
        %{"draft" => "Fixture draft", "round" => round},
        [usage_microunits: 0] ++ options
      )

    Map.put(result, :receipt_ref, sign(envelope, result))
  end

  def valid?(envelope, %{receipt_ref: receipt} = result) do
    expected = sign(envelope, result)
    byte_size(receipt) == byte_size(expected) and :crypto.hash_equals(receipt, expected)
  end

  def valid?(_, _), do: false

  defp sign(envelope, result) do
    bytes = :erlang.term_to_binary({envelope, Map.delete(result, :receipt_ref)}, [:deterministic])

    :crypto.mac(:hmac, :sha256, Application.fetch_env!(:dashboard_host, :receipt_key), bytes)
    |> Base.encode16(case: :lower)
  end

  defp fingerprint(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
end
