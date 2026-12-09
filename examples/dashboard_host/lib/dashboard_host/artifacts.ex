# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.Artifacts do
  @moduledoc """
  A host-owned report fixture. It materializes only available bounded output from
  the public attempt query; it is not an artifact store or full-output export.
  """

  def path(target, kind \\ "report.json") do
    segments = [target.workflow_id, target.step_id, target.attempt_id, kind]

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

      {:error, state} when state in [:omitted, :expired] ->
        {:ok, [%{label: label, status: state}]}

      {:error, :not_found} ->
        {:ok, []}

      error ->
        error
    end
  end

  def usage_catalog(access, target) do
    case download(access, target, "accounting.json") do
      {:ok, artifact} ->
        {:ok,
         [
           %{
             label: "Current accounting record · redacted JSON",
             status: :available,
             path:
               Loom.Dashboard.Live.path(path(target, "accounting.json"), %{
                 "workspace" => Map.get(access, :workspace)
               }),
             byte_size: artifact.byte_size,
             sha256: artifact.sha256
           }
         ]}

      error ->
        error
    end
  end

  def download(access, target, kind \\ "report.json") do
    report =
      if kind == "accounting.json", do: accounting(access, target), else: fetch(access, target)

    with {:ok, report} <- report do
      bytes = report |> :json.encode(&encode/2) |> IO.iodata_to_binary()

      {:ok,
       %{
         bytes: bytes,
         byte_size: byte_size(bytes),
         sha256: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
       }}
    end
  end

  # Atom-keyed map traversal can differ between VMs as atoms are loaded in a
  # different order. Export bytes and their digest must survive that change.
  defp encode(value, encoder) when is_map(value) do
    value
    |> Enum.map(fn {key, item} -> {to_string(key), item} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> :json.encode_key_value_list(encoder)
  end

  defp encode(value, encoder), do: :json.encode_value(value, encoder)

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
      # This fixture models a host-owned expiry policy. Native backups do not
      # contain this policy; production hosts must retain it alongside their bytes.
      expiry =
        Map.get(
          Application.get_env(:dashboard_host, :artifact_expirations, %{}),
          target.attempt_id
        )

      cond do
        is_integer(expiry) and expiry <= System.os_time(:millisecond) ->
          {:error, :expired}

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

  # A redacted native accounting record, not a provider invoice or signed receipt body.
  defp accounting(access, target) do
    with true <- Application.get_env(:dashboard_host, :allow_artifacts, true),
         {:ok, evidence} <-
           Loom.attempt(
             access.instance,
             access.context,
             target.workflow_id,
             target.step_id,
             target.attempt_id
           ) do
      {:ok,
       Map.merge(target, %{
         schema_version: 1,
         kind: "redacted_accounting_record",
         budget: evidence.budget,
         usage_history: evidence.usage_history
       })}
    else
      _ -> {:error, :unavailable}
    end
  end
end
