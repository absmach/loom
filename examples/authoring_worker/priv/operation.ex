defmodule AuthoringWorker.Operation do
  @moduledoc "Deterministic AF1 operations: no provider, shell, network or publication."
  # The same source is copied to consumer scaffolds, where it can be revised and
  # tested locally. A remote worker must explicitly package reviewed changes.
  def result(envelope) do
    input = envelope["input"]
    step = input["step"] || %{}
    workflow = input["workflow"] || %{}
    deps = input["dependencies"] || %{}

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
          {"completed", %{"source" => step["source"], "language" => "elixir"}}

        "authoring.verify" ->
          source = deps |> Map.values() |> Enum.find_value("", & &1["source"])
          passed = String.contains?(source, step["contains"])
          {if(passed, do: "completed", else: "failed"), %{"passed" => passed}}
      end

    %{
      "outcome" => outcome,
      "output" => output,
      "usage_microunits" => 0,
      "receipt_ref" => "authoring:" <> envelope["operation_id"]
    }
  end
end
