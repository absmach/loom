# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule SampleWorker.Operation do
  @moduledoc "Deterministic local result with a durable receipt for recovery. Calls no provider."
  def execute(envelope, control, options) do
    true = Loom.Client.Worker.Runtime.allowed?(control)

    case recover(envelope, options) do
      :unknown ->
        result =
          if String.starts_with?(envelope["operation"], "authoring."),
            do: AuthoringWorker.Operation.result(envelope),
            else: %{
              "outcome" => "completed",
              "usage_microunits" => 0,
              "receipt_ref" => "sample:" <> envelope["operation_id"],
              "output" => %{"text" => text(envelope["operation"]), "mode" => "deterministic"}
            }

        # The only effect is this receipt. Publish a flushed file atomically;
        # a leftover temporary file never counts as observed completion.
        path = path(envelope, options)
        :ok = File.write(path <> ".tmp", Jason.encode!(result), [:sync])
        :ok = File.rename(path <> ".tmp", path)
        result

      result ->
        result
    end
  end

  def recover(envelope, options) do
    case File.read(path(envelope, options)) do
      {:ok, bytes} -> Jason.decode!(bytes)
      {:error, :enoent} -> :unknown
      {:error, reason} -> raise File.Error, reason: reason, action: "read sample receipt"
    end
  end

  defp path(envelope, %{directory: directory}) do
    key = :crypto.hash(:sha256, envelope["operation_id"]) |> Base.encode16(case: :lower)
    Path.join(directory, key <> ".json")
  end

  defp text("sample.draft"), do: "A sample draft produced by the independent Loom worker."
  defp text("sample.review"), do: "Sample review complete. No model provider was called."
end
