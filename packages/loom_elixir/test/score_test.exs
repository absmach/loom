# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomScoreTest do
  # Runs are scored from code and from outside; scores aggregate per workflow
  # and worker build, and a ramp whose runs score low rolls itself back.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      quality = envelope.input["workflow"]["quality"]

      {:ok, _} =
        Loom.Journal.score(options, "self-check", "quality", quality, comment: "own check")

      if :persistent_term.get(:loom_score_crash, false) do
        :persistent_term.erase(:loom_score_crash)
        raise "crash after scoring"
      end

      Loom.Operation.result(envelope, :completed, %{"answer" => 42})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "scores"},
    actor: %{id: "evaluator", authority_ref: "grant"}
  }

  setup do
    on_exit(fn -> :persistent_term.erase(:loom_score_crash) end)

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"agent", "1"} => %{module: Agent, options: %{}, effect: :read_only, journaled: true}
         }}
      )

    %{i: i}
  end

  defp run(i, id, quality) do
    d =
      Loom.Workflow.new("scored",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 2,
          max_attempts: 3,
          max_duration_ms: 60_000,
          max_output_bytes: 1024,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("agent", "agent", "1")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, %{"quality" => quality}))

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    {run, done}
  end

  defp score(i, run, id, value, extra \\ %{}) do
    Loom.score_run(
      i,
      @context,
      Map.merge(%{workflow_id: run, score_id: id, name: "quality", value: value}, extra)
    )
  end

  test "code and evaluators score a run once each; scores aggregate per workflow", %{i: i} do
    :persistent_term.put(:loom_score_crash, true)
    {run, done} = run(i, "first", 0.9)
    # The crashed attempt had scored: its retry did not score again.
    assert [%{name: "quality", value: 0.9, comment: "own check", source: %{step_id: "agent"}}] =
             done.scores

    # An evaluator scores the finished run; a resend is the same score.
    assert {:ok, %{score_id: "eval-1", value: 0.5}} =
             score(i, run, "eval-1", 0.5, %{comment: "too long"})

    assert {:ok, %{value: 0.5}} = score(i, run, "eval-1", 0.5, %{comment: "too long"})
    assert {:error, %{code: :idempotency_conflict}} = score(i, run, "eval-1", 0.6)
    assert {:error, %{code: :invalid_input}} = score(i, run, "eval-2", "high")

    {:ok, s} = Loom.get(i, @context, run)
    assert Enum.map(s.scores, & &1.value) == [0.9, 0.5]

    {_, _} = run(i, "second", 0.4)

    assert {:ok, %{scores: [row]}} = Loom.score_summary(i, @context, workflow: "scored")

    assert %{
             workflow: "scored",
             worker_build: :null,
             name: "quality",
             count: 3,
             min: 0.4,
             max: 0.9
           } = row

    assert_in_delta row.average, 0.6, 1.0e-9

    assert {:ok, %{scores: []}} = Loom.score_summary(i, @context, name: "other")
  end

  test "a ramp whose runs score below its rule rolls itself back", %{i: i} do
    build = fn id, rev, command ->
      Loom.set_worker_build(
        i,
        @context,
        Map.merge(%{command_id: id, expected_revision: rev, reason: "test"}, command)
      )
    end

    {:ok, _} = build.("v1", 0, %{current: "v1"})

    {:ok, %{ramp: %{build: "v2"}}} =
      build.("ramp", 1, %{
        current: "v1",
        ramp: %{
          build: "v2",
          percent: 99,
          rollback: %{score: %{name: "quality", min_scores: 2, below: 0.5}}
        }
      })

    ramped =
      for n <- 1..6,
          {run, done} = run(i, "r#{n}", 0.2),
          done.worker_build == "v2",
          do: run

    assert length(ramped) >= 2

    {:ok, setting} = Loom.worker_build(i, @context)
    assert setting.ramp == :null
    assert %{build: "v2", scores: %{count: 2}} = setting.rolled_back
    assert setting.reason =~ "average quality score"

    # A rule needs failures (both fields) or a score.
    assert {:error, %{code: :invalid_rollback}} =
             build.("bad", setting.revision, %{
               current: "v1",
               ramp: %{build: "v3", percent: 10, rollback: %{min_runs: 5}}
             })

    assert {:ok, %{scores: rows}} = Loom.score_summary(i, @context, worker_build: "v2")
    assert [%{count: count, average: avg}] = rows
    assert count >= 2
    assert_in_delta avg, 0.2, 1.0e-9
  end
end
