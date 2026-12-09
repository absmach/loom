# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.Inspection do
  @moduledoc "Bounded non-coding evidence from the exact authorized attempt output."
  def fetch(access, target) do
    with true <- Application.get_env(:dashboard_host, :allow_inspection, true),
         {:ok, evidence} <-
           Loom.attempt(
             access.instance,
             access.context,
             target.workflow_id,
             target.step_id,
             target.attempt_id
           ) do
      panels =
        if evidence.output_available && !Map.get(evidence, :output_omitted, false),
          do: project(evidence.output),
          else: []

      {:ok, %{schema_version: 1, target: target, panels: panels}}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp project(%{"draft" => draft, "version" => version} = output)
       when is_binary(draft) and is_binary(version) do
    evaluation = output["evaluation"]
    provenance = provenance(if(is_map(evaluation), do: evaluation["provenance"]), draft)

    content_status =
      cond do
        is_nil(evaluation) -> if(String.trim(draft) == "", do: :failed, else: :passed)
        is_nil(provenance) -> :unknown
        true -> status(evaluation["content_present"])
      end

    [
      %{
        id: "draft-facts",
        title: "Draft artifact",
        kind: :facts,
        items: [
          %{label: "Version", value: version},
          %{label: "Evaluation source", value: "Local demo fixture"}
        ]
      },
      %{
        id: "draft-checks",
        title: "Draft evaluation",
        kind: :checks,
        provenance: provenance,
        items: [
          %{
            label: "Draft content present",
            status: content_status,
            detail: "Checks only whether this recorded draft has text."
          },
          %{
            label: "Editorial quality",
            status: :unknown,
            detail: "No editorial evaluator result was supplied."
          }
        ]
      },
      %{id: "draft-text", title: "Draft text", kind: :text, text: draft, truncated: false}
    ]
  end

  defp project(%{"candidate" => candidate, "approved" => approved} = output) do
    provenance = provenance(output["review_provenance"], candidate["draft"])

    status =
      if output["review_provenance"] && is_nil(provenance), do: :unknown, else: status(approved)

    project(candidate) ++
      [
        %{
          id: "review-outcome",
          title: "Recorded review",
          kind: :checks,
          provenance: provenance,
          items: [
            %{
              label: "Fixture review outcome",
              status: status,
              detail:
                "Recorded by the deterministic demo reviewer. This is not an independent editorial evaluation."
            }
          ]
        }
      ]
  end

  defp project(_), do: []

  defp provenance(%{"subject_digest" => digest} = value, draft) when is_binary(draft) do
    if digest == :crypto.hash(:sha256, draft) |> Base.encode16(case: :lower) do
      for key <- [
            :evaluator,
            :version,
            :subject_label,
            :subject_digest,
            :source_attempt_id,
            :recorded_at_unix_ms,
            :environment
          ],
          into: %{},
          do: {key, value[Atom.to_string(key)]}
    end
  end

  defp provenance(_, _), do: nil
  defp status(true), do: :passed
  defp status(false), do: :failed
  defp status(_), do: :unknown
end
