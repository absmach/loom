# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule AuthoringWorker.Operation do
  @moduledoc "Deterministic AF1 operations: no provider, shell, network or publication."
  # The same source is copied to consumer scaffolds, where it can be revised and
  # tested locally. A remote worker must explicitly package reviewed changes.
  def result(envelope) do
    input = envelope["input"]
    step = input["step"] || %{}
    workflow = input["workflow"] || %{}
    deps = input["dependencies"] || %{}

    loop = envelope["loop"] || %{}

    {outcome, output} =
      case envelope["operation"] do
        "authoring.extract" ->
          {"completed", %{"text" => String.trim(workflow["text"] || ""), "source" => "fixture"}}

        "authoring.check" ->
          text = deps |> Map.values() |> Enum.find_value("", & &1["text"])
          passed = String.length(text) >= step["min_length"]

          {if(passed, do: "completed", else: "failed"),
           %{"passed" => passed, "length" => String.length(text)}}

        "authoring.label" ->
          {"completed", %{"label" => step["label"]}}

        "authoring.publish" ->
          {"completed", %{"published" => true, "destination" => "fixture-only"}}

        "authoring.generate" ->
          source =
            if (loop["iteration"] || 1) > 1,
              do: workflow["repair_source"] || step["source"],
              else: step["source"]

          {"completed", %{"source" => source, "language" => "elixir"}}

        "authoring.verify" ->
          source = deps |> Map.values() |> Enum.find_value("", & &1["source"])
          passed = String.contains?(source, step["contains"])
          {if(passed, do: "completed", else: "failed"), %{"passed" => passed}}
      end

    result = %{
      "outcome" => outcome,
      "output" => output,
      "usage_microunits" => 0,
      "receipt_ref" => "authoring:" <> envelope["operation_id"]
    }

    if loop["phase"] == "verify" do
      digest =
        :crypto.hash(:sha256, :erlang.term_to_binary(deps, [:deterministic]))
        |> Base.encode16(case: :lower)

      result
      |> Map.put("outcome", "completed")
      |> Map.put("progress", %{
        "candidate_digest" => digest,
        "progress_digest" => digest,
        "decision" => if(output["passed"], do: "satisfied", else: "repair")
      })
    else
      result
    end
  end
end
