# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.Operation do
  @moduledoc false
  @behaviour Loom.Operation
  alias Loom.Code.{Repository, Receipt}

  @impl true
  def execute(envelope, config) do
    if config.stage in ["workspace", "validate", "candidate", "publish"] do
      Loom.Measurements.report(config, %{schema_version: 1, status: :not_applicable, counters: []})
    end

    # The native worker is the sole lifecycle owner. No private jobs or task store.
    remaining = envelope.deadline_unix_ms - System.os_time(:millisecond)
    config = %{config | timeout_ms: max(1, min(config.timeout_ms, remaining))}
    {repository, worktree} = Repository.settings(envelope, config)
    state = envelope.input["dependencies"] |> Map.values() |> Enum.find(%{}, &is_map/1)
    {outcome, output} = stage(config.stage, envelope, repository, worktree, state, config)

    evidence =
      if config.stage == "review" and outcome == :completed,
        do: [progress: progress(output)],
        else: []

    result = Loom.Operation.result(envelope, outcome, output, evidence)
    Map.put(result, :receipt_ref, Receipt.sign(envelope, result, config.receipt_key))
  end

  defp progress(state) do
    checks = Enum.map(state["validation"]["checks"], & &1["passed"])

    %{
      candidate_digest: fingerprint(state["tree"]),
      progress_digest: fingerprint({checks, state["approved"]}),
      decision: if(state["approved"], do: :satisfied, else: :repair)
    }
  end

  defp fingerprint(value),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
      |> Base.encode16(case: :lower)

  defp stage("workspace", _, repository, worktree, _, config),
    do: {:completed, Repository.create!(repository, worktree, config)}

  defp stage("plan", envelope, _, worktree, state, config) do
    %{"plan" => plan} = agent(:plan, envelope, worktree, state, config)
    true = is_binary(plan) and byte_size(plan) <= 1024
    {:completed, Map.put(state, "plan", plan)}
  end

  defp stage(stage, _, _, _, %{"approved" => true} = state, config)
       when stage in ["code", "validate", "review"] do
    Loom.Measurements.report(config, %{schema_version: 1, status: :not_applicable, counters: []})
    {:completed, state}
  end

  defp stage("code", envelope, _, worktree, state, config) do
    _ = agent(:code, envelope, worktree, state, config)
    {:completed, state |> Map.delete("validation") |> Map.delete("tree")}
  end

  defp stage("validate", envelope, repository, worktree, state, config) do
    environment = Loom.Code.EvaluationEnvironment.capture(worktree, config)

    evidence =
      Enum.map(repository.checks, fn {program, args} ->
        runtime =
          Map.put(Repository.runtime(worktree, config), :on_output, fn line ->
            Loom.Activity.emit(config, %{
              schema_version: 1,
              kind: :log,
              level: :info,
              text: line,
              metadata: %{"source" => "validation", "program" => program}
            })
          end)

        case Loom.Code.Process.run(program, args, runtime) do
          {:ok, _} ->
            %{"passed" => true}

          {:error, %{reason: :nonzero_exit} = details} ->
            %{"passed" => false, "output" => excerpt(details.output, 128)}

          {:error, details} ->
            raise "validation interrupted: #{inspect(details)}"
        end
      end)

    tree = Repository.tree!(worktree, config)

    environment =
      Loom.Code.EvaluationEnvironment.candidate(environment, worktree, tree, repository, config)

    validation = %{
      "passed" => Enum.all?(evidence, & &1["passed"]),
      "checks" => evidence,
      "provenance" => %{
        "evaluator" => "Loom Code validation",
        "version" => fingerprint({:validation_v1, repository.checks}),
        "subject_label" => "Tree recorded after validation",
        "subject_digest" => tree,
        "source_attempt_id" => envelope.attempt_id,
        "recorded_at_unix_ms" => System.os_time(:millisecond),
        "environment" => environment
      }
    }

    {:completed,
     state
     |> Map.put("validation", validation)
     |> Map.put("tree", tree)}
  end

  defp stage("review", envelope, _, worktree, state, config) do
    %{"approved" => approved, "feedback" => feedback} =
      agent(:review, envelope, worktree, state, config)

    true = is_boolean(approved) and is_binary(feedback) and byte_size(feedback) <= 1024
    # A reviewer may inspect files, but cannot approve a tree it changed.
    same_tree = Repository.tree!(worktree, config) == state["tree"]
    approved = approved and state["validation"]["passed"] and same_tree
    {:completed, state |> Map.put("approved", approved) |> Map.put("feedback", feedback)}
  end

  defp stage("candidate", _, _, worktree, %{"approved" => true} = state, config),
    do: {:completed, Repository.candidate!(worktree, state, config)}

  defp stage("candidate", _, _, _, state, _),
    do: {:failed, Map.put(state, "reason", "repair_limit_exhausted")}

  defp stage("publish", envelope, repository, _, state, config),
    do: {:completed, Repository.publish!(repository, envelope, state, config)}

  defp agent(stage, envelope, worktree, state, config) do
    request = %{
      worktree: worktree,
      objective: envelope.input["workflow"]["objective"],
      state: state,
      timeout_ms: config.timeout_ms,
      max_output_bytes: config.max_output_bytes
    }

    %{module: module, options: options} = config.agent

    options = Map.merge(options, Map.take(config, [:loom_activity, :loom_measurements]))

    case module.execute(stage, request, options) do
      {:ok, output} when is_map(output) -> output
      other -> raise "agent outcome uncertain: #{inspect(other)}"
    end
  end

  defp excerpt(text, bytes) do
    text
    |> String.slice(0, bytes)
    |> then(fn value ->
      if byte_size(value) <= bytes,
        do: value,
        else: excerpt(String.slice(value, 0, div(bytes, 4)), bytes)
    end)
  end
end
