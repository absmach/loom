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

  defp project(%{"draft" => draft, "version" => version})
       when is_binary(draft) and is_binary(version) do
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
        items: [
          %{
            label: "Draft content present",
            status: if(String.trim(draft) == "", do: :failed, else: :passed),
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

  defp project(%{"candidate" => candidate, "approved" => approved}) do
    status =
      case approved do
        true -> :passed
        false -> :failed
        _ -> :unknown
      end

    project(candidate) ++
      [
        %{
          id: "review-outcome",
          title: "Recorded review",
          kind: :checks,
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
end
