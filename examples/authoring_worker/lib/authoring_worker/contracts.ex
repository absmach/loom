# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule AuthoringWorker.Contracts do
  @moduledoc "Public, versioned contracts for deterministic authoring examples."
  def all do
    string = %{"type" => "string", "maxLength" => 4096}
    boolean = %{"type" => "boolean"}
    integer = %{"type" => "integer", "minimum" => 0, "maximum" => 4096}

    %{
      {"authoring.extract", "1"} =>
        contract("Trim the workflow text.", %{}, %{"text" => string, "source" => string}),
      {"authoring.check", "1"} =>
        contract("Check extracted text length.", %{"min_length" => integer}, %{
          "passed" => boolean,
          "length" => integer
        }),
      {"authoring.label", "1"} =>
        contract("Label the document in a parallel branch.", %{"label" => string}, %{
          "label" => string
        }),
      {"authoring.publish", "1"} =>
        contract("Record fixture publication after approval; no external publication.", %{}, %{
          "published" => boolean,
          "destination" => string
        }),
      {"authoring.generate", "1"} =>
        contract(
          "Return a deterministic source candidate; does not execute code.",
          %{"source" => string},
          %{"source" => string, "language" => string}
        ),
      {"authoring.verify", "1"} =>
        contract(
          "Check a source candidate contains the required text.",
          %{"contains" => string},
          %{"passed" => boolean}
        )
    }
  end

  defp contract(description, input, output),
    do: %{
      "description" => description,
      "input_schema" => object(input),
      "output_schema" => object(output)
    }

  defp object(fields),
    do: %{
      "type" => "object",
      "properties" => fields,
      "required" => Enum.sort(Map.keys(fields)),
      "additionalProperties" => false
    }
end
