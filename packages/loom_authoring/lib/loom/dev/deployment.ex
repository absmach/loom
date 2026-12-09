# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dev.Deployment do
  @moduledoc "Reviewed JSON artifacts for trusted host deployment; never uploads executable code."
  alias Loom.Authoring

  def artifact(source, catalogue) do
    report = Authoring.validate(source, catalogue)

    if report.valid do
      {:ok, definition} = Authoring.decode(source)
      {:ok, encoded} = Authoring.encode(definition)

      {:ok,
       %{
         schema_version: 1,
         profile: "workflow-v1",
         definition: Jason.decode!(encoded),
         definition_digest: report.definition_digest,
         requirements: requirements(definition, catalogue),
         summary: report.summary
       }}
    else
      {:ok, report}
    end
  end

  # Policy is host-owned configuration, never supplied as tool arguments. Review
  # binds the complete artifact, including the published operation contracts.
  def promote(artifact, policy, capabilities, catalogue) do
    with true <- policy["schema_version"] == 1,
         true <- artifact["schema_version"] == 1,
         true <- artifact["profile"] == "workflow-v1",
         true <-
           "workflow-v1" in [capabilities["profile"] | capabilities["compatible_profiles"] || []],
         {:ok, rebuilt} <- artifact(artifact["definition"], catalogue),
         true <- rebuilt[:valid] != false,
         true <- normalize(rebuilt) == artifact,
         digest <- digest(artifact),
         review when is_map(review) <-
           Enum.find(policy["approved"] || [], &(&1["artifact_digest"] == digest)),
         true <- is_binary(review["receipt_ref"]) and byte_size(review["receipt_ref"]) > 0,
         true <-
           is_integer(review["expires_at_unix_ms"]) and
             review["expires_at_unix_ms"] > System.os_time(:millisecond),
         target when is_binary(target) <- policy["target"],
         directory when is_binary(directory) <- policy["registry_directory"],
         true <- Path.type(directory) == :absolute,
         {:ok, definition} <- Authoring.decode(artifact["definition"]),
         {:ok, bytes} <- Authoring.encode(definition),
         {:ok, registration} <- register(definition, bytes, directory) do
      {:ok,
       %{
         schema_version: 1,
         target: target,
         registration: registration,
         artifact_digest: digest,
         definition_digest: artifact["definition_digest"],
         review_receipt_ref: review["receipt_ref"],
         state: "staged",
         next:
           "Deploy/restart the trusted host, then verify the scoped catalogue digest before submission."
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, %{schema_version: 1, error: %{code: "promotion_denied_or_incompatible"}}}
    end
  end

  def digest(value) do
    :crypto.hash(:sha256, :erlang.term_to_binary(normalize(value), [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  defp normalize(value), do: value |> Jason.encode!() |> Jason.decode!()

  defp requirements(definition, catalogue) do
    Authoring.operation_uses(definition)
    |> Enum.map(fn {op, _} ->
      contract =
        Enum.find(
          catalogue,
          &(&1["operation"] == op.operation and &1["version"] == op.operation_version)
        )

      Map.take(
        contract,
        ~w(operation version effect dispatch reserve_microunits input_schema output_schema)
      )
    end)
    |> Enum.uniq()
    |> Enum.sort_by(&{&1["operation"], &1["version"]})
  end

  def register(definition, bytes, directory) do
    identity =
      :crypto.hash(:sha256, definition.name <> "\0" <> definition.definition_version)
      |> Base.encode16(case: :lower)

    File.mkdir_p!(directory)
    target = Path.join(directory, identity <> ".json")
    temporary = target <> "." <> Base.encode16(:crypto.strong_rand_bytes(8)) <> ".tmp"
    File.write!(temporary, bytes, [:exclusive, :sync])

    try do
      case File.ln(temporary, target) do
        :ok ->
          {:ok, target}

        {:error, :eexist} ->
          if File.read!(target) == bytes,
            do: {:ok, target},
            else: {:error, %{schema_version: 1, error: %{code: "immutable_version_conflict"}}}

        {:error, reason} ->
          raise File.Error, reason: reason, action: "register definition"
      end
    after
      File.rm(temporary)
    end
  end
end
