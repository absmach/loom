defmodule DashboardHost.Artifacts do
  @moduledoc """
  A host-owned report fixture. It materializes only available bounded output from
  the public attempt query; it is not an artifact store or full-output export.
  """

  def path(target) do
    segments = [target.workflow_id, target.step_id, target.attempt_id, "report.json"]

    "/demo/artifacts/" <>
      Enum.map_join(segments, "/", &URI.encode(&1, fn c -> URI.char_unreserved?(c) end))
  end

  def fetch(access, target) do
    with true <- Application.get_env(:dashboard_host, :allow_artifacts, true),
         {:ok, evidence} <-
           Loom.attempt(
             access.instance,
             access.context,
             target.workflow_id,
             target.step_id,
             target.attempt_id
           ) do
      if evidence.output_available and not Map.get(evidence, :output_omitted, false) do
        {:ok,
         Map.merge(target, %{
           schema_version: 1,
           operation: evidence.operation,
           status: evidence.status,
           output: evidence.output
         })}
      else
        {:error, :not_found}
      end
    else
      _ -> {:error, :unavailable}
    end
  end
end
