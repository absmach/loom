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

  def catalog(access, target) do
    label = "Execution report · JSON"

    case download(access, target) do
      {:ok, artifact} ->
        {:ok,
         [
           %{
             label: label,
             status: :available,
             byte_size: artifact.byte_size,
             sha256: artifact.sha256,
             path:
               Loom.Dashboard.Live.path(path(target), %{
                 "workspace" => Map.get(access, :workspace)
               })
           }
         ]}

      {:error, :omitted} ->
        {:ok, [%{label: label, status: :omitted}]}

      {:error, :not_found} ->
        {:ok, []}

      error ->
        error
    end
  end

  def download(access, target) do
    with {:ok, report} <- fetch(access, target) do
      bytes = report |> :json.encode() |> IO.iodata_to_binary()

      {:ok,
       %{
         bytes: bytes,
         byte_size: byte_size(bytes),
         sha256: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
       }}
    end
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
      cond do
        Map.get(evidence, :output_omitted, false) ->
          {:error, :omitted}

        evidence.output_available ->
          {:ok,
           Map.merge(target, %{
             schema_version: 1,
             operation: evidence.operation,
             status: evidence.status,
             output: evidence.output
           })}

        true ->
          {:error, :not_found}
      end
    else
      _ -> {:error, :unavailable}
    end
  end
end
