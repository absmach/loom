# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.Commands do
  @moduledoc """
  Wire builders for reviewed string-keyed snapshots. They freeze supplied revisions
  and identities, never fetch fresh state, generate IDs or authorize execution.
  Validation and eligibility remain server responsibilities.
  """
  def revision(snapshot, command_id),
    do: %{"command_id" => command_id, "expected_revision" => Map.fetch!(snapshot, "revision")}

  def cancel(snapshot, command_id, reason),
    do: Map.put(revision(snapshot, command_id), "reason", reason)

  def attempt(snapshot, step, attempt, command_id),
    do: Map.merge(revision(snapshot, command_id), %{"step_id" => step, "attempt_id" => attempt})

  def schedule_retry(snapshot, step, attempt, command_id, at),
    do: Map.put(attempt(snapshot, step, attempt, command_id), "not_before_unix_ms", at)

  def cancel_retry(snapshot, command_id),
    do:
      Map.put(
        revision(snapshot, command_id),
        "schedule_command_id",
        snapshot["continuation"]["retry_schedule"]["command_id"]
      )

  def capacity(snapshot, command_id, limit, reason),
    do: Map.put(cancel(snapshot, command_id, reason), "max_workers", limit)

  def outstanding_capacity(snapshot, command_id, limit, reason),
    do: Map.put(cancel(snapshot, command_id, reason), "max_outstanding", limit)

  def budget(snapshot, command_id, limit, reason),
    do: Map.put(cancel(snapshot, command_id, reason), "budget_microunits", limit)

  def set_schedule(snapshot, command_id, enabled, reason),
    do: Map.put(cancel(snapshot, command_id, reason), "enabled", enabled)

  def trigger_schedule(snapshot, command_id, reason), do: cancel(snapshot, command_id, reason)

  def submit(workflow, version, command_id, host_run_id, input, options \\ []) do
    body = %{
      "workflow" => workflow,
      "version" => version,
      "command_id" => command_id,
      "host_run_id" => host_run_id,
      "input" => input
    }

    Enum.reduce(options, body, fn
      {:session, value}, acc -> Map.put(acc, "session", value)
      {:span_id, value}, acc -> Map.put(acc, "span_id", value)
      {:priority, value}, acc -> Map.put(acc, "priority", to_string(value))
    end)
  end

  def decide_gate(snapshot, step, command_id, decision, receipt_ref) do
    case Enum.find(Map.fetch!(snapshot, "steps"), &(&1["id"] == step)) do
      %{"status" => "waiting_gate", "gate" => gate} ->
        {:ok,
         Map.merge(
           revision(snapshot, command_id),
           Map.take(gate, ["gate_id", "candidate_digest", "evidence_digest", "policy_version"])
         )
         |> Map.merge(%{"decision" => to_string(decision), "receipt_ref" => receipt_ref})}

      _ ->
        {:error, %{reason: :gate_not_waiting}}
    end
  end

  def bulk_cancel(snapshots, command_id, reason) do
    %{
      "command_id" => command_id,
      "reason" => reason,
      "targets" =>
        Enum.map(
          snapshots,
          &%{
            "workflow_id" => Map.fetch!(&1, "workflow_id"),
            "expected_revision" => Map.fetch!(&1, "revision")
          }
        )
    }
  end

  def bulk_retry(snapshots, command_id, reason) do
    body = bulk_cancel(snapshots, command_id, reason)

    Map.put(
      body,
      "targets",
      Enum.zip_with(body["targets"], snapshots, fn target, snapshot ->
        Map.merge(target, Map.take(snapshot["continuation"]["retry"], ["step_id", "attempt_id"]))
      end)
    )
  end

  def report_attempt(evidence, command_id, reason, changes) do
    report = Map.fetch!(evidence, "attempt_report")
    Map.merge(changes, cancel(report, command_id, reason))
  end

  def correct_usage(snapshot, evidence, command_id, total, receipt_ref, reason) do
    case evidence["budget"]["usage_microunits"] do
      previous when is_integer(previous) ->
        {:ok,
         Map.merge(cancel(snapshot, command_id, reason), %{
           "expected_usage_microunits" => previous,
           "usage_microunits" => total,
           "receipt_ref" => receipt_ref
         })}

      _ ->
        {:error, %{reason: :usage_unknown}}
    end
  end

  def create_schedule(workflow, version, schedule_id, command_id, input, options) do
    settings = Map.new(options, fn {key, value} -> {to_string(key), value} end)

    Map.merge(%{"enabled" => false, "timezone" => "UTC"}, settings)
    |> Map.merge(%{
      "workflow" => workflow,
      "version" => version,
      "schedule_id" => schedule_id,
      "command_id" => command_id,
      "input" => input
    })
  end
end
