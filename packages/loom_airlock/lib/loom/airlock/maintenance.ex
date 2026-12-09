# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Airlock.Maintenance do
  @moduledoc """
  Bounded recovery operation for a normal durable Loom UTC schedule. Use a
  dedicated operation registration, `overlap: forbid`, and coalescing misfires.
  Options include the original worker client, session journal, stop evidence
  module and gateway process. Scope each instance to one worker/service binding.
  """
  alias Loom.Client.Worker, as: W
  alias Loom.Client.Worker.Journal

  def execute(envelope, control, opts) do
    if Loom.Client.Worker.Runtime.allowed?(control) do
      usage = Loom.Airlock.Gateway.drain(opts.gateway)
      sessions = sweep(opts)

      %{
        "outcome" => "completed",
        "output" => %{"usage_delivered" => usage.delivered, "sessions_reconciled" => sessions},
        "receipt_ref" => "maintenance-" <> envelope["attempt_id"]
      }
    else
      :unknown
    end
  end

  @doc "Reclaim a bounded page of service-confirmed completed and stopped receipts only."
  def prune_completed(opts) do
    Journal.page(opts.journal, 16)
    |> Enum.count(fn entry ->
      case W.status(opts.client, entry["identity"]) do
        {:ok, %{"completion_recorded" => true, "runtime_session" => %{"state" => "stopped"}}} ->
          :ok = Journal.delete(opts.journal, entry["identity"]["attempt_id"])
          true

        _ ->
          false
      end
    end)
  end

  def sweep(opts) do
    Journal.page(opts.journal, 16)
    |> Enum.count(fn entry ->
      case W.status(opts.client, entry["identity"]) do
        {:ok, %{"completion_recorded" => true, "runtime_session" => %{"state" => "stopped"}}} ->
          :ok = Journal.delete(opts.journal, entry["identity"]["attempt_id"])
          true

        _ ->
          case Loom.Airlock.Operation.recover_entry(entry, opts) do
            result when is_map(result) ->
              match?({:ok, _}, W.complete(opts.client, Map.merge(result, entry["identity"])))

            _ ->
              false
          end
      end
    end)
  end
end
