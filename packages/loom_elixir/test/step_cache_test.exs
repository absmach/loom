# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomStepCacheTest do
  # The cross-run cache on the virtual clock: journaled calls and whole steps
  # reuse a result recorded by an earlier run with the same input, per scope and
  # within the TTL; mutations are never cached.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # A step that counts as one expensive model call.
  defmodule Summarize do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:ran, envelope.workflow_id})
      doc = envelope.input["workflow"]["doc"]
      Loom.Operation.result(envelope, :completed, %{"summary" => "summary of #{doc}"})
    end
  end

  # Journaled code whose model call may come from the cache.
  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      prompt = envelope.input["workflow"]["prompt"]

      reply =
        Loom.Journal.step(
          options,
          "model",
          String.to_existing_atom(envelope.input["workflow"]["effect"] || "billable"),
          %{"prompt" => prompt},
          fn ->
            send(owner, {:called, envelope.workflow_id})
            {:ok, %{"answer" => "answer to #{prompt}"}}
          end,
          cache: %{ttl_ms: 60_000}
        )

      send(owner, {:reply, envelope.workflow_id, reply})
      Loom.Operation.result(envelope, :completed, %{})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "cache"},
    actor: %{id: "user", authority_ref: "grant"}
  }
  @limits %{
    max_steps: 2,
    max_attempts: 1,
    max_duration_ms: 86_400_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    Loom.Clock.virtual()
    on_exit(fn -> :loom_clock.virtual(false) end)

    i =
      start_supervised!(
        {Loom,
         id: "cache-#{System.unique_integer([:positive])}",
         storage: :ets,
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"llm.summarize", "1"} => %{
             module: Summarize,
             options: %{owner: self()},
             effect: :read_only
           },
           {"shop.charge", "1"} => %{
             module: Summarize,
             options: %{owner: self()},
             effect: :idempotent_mutation
           },
           {"agent.call", "1"} => %{
             module: Agent,
             options: %{owner: self()},
             effect: :read_only,
             journaled: true
           }
         }}
      )

    %{i: i}
  end

  defp run(i, definition, id, input, context \\ @context) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, context, Loom.Workflow.submission(definition, id, id, input))

    {:ok, done} = Loom.Testing.await_status(i, context, run, :completed)
    {run, done}
  end

  defp agent do
    Loom.Workflow.new("agent", definition_version: "1", policy_version: "1", limits: @limits)
    |> Loom.Workflow.operation("think", "agent.call", "1")
  end

  defp summarize(cache) do
    Loom.Workflow.new("summarize", definition_version: "1", policy_version: "1", limits: @limits)
    |> Loom.Workflow.operation("summarize", "llm.summarize", "1", cache: cache)
  end

  test "a journaled call reuses another run's result for the same input until it expires", %{i: i} do
    {first, _} = run(i, agent(), "a1", %{"prompt" => "hi"})
    assert_receive {:called, ^first}
    assert_receive {:reply, ^first, {:ok, %{"answer" => "answer to hi"}}}

    {second, _} = run(i, agent(), "a2", %{"prompt" => "hi"})
    refute_received {:called, ^second}
    assert_receive {:reply, ^second, {:ok, %{"answer" => "answer to hi"}}}
    {:ok, %{entries: [entry]}} = Loom.journal(i, @context, second, "think")
    assert entry.cached_from.workflow_id == first

    {other, _} = run(i, agent(), "a3", %{"prompt" => "bye"})
    assert_receive {:called, ^other}

    # Another tenant never sees it.
    tenant = put_in(@context.scope.tenant, "other")
    {isolated, _} = run(i, agent(), "a4", %{"prompt" => "hi"}, tenant)
    assert_receive {:called, ^isolated}

    {:ok, _} = Loom.Clock.advance(60_000)
    {expired, _} = run(i, agent(), "a5", %{"prompt" => "hi"})
    assert_receive {:called, ^expired}
  end

  test "mutations cannot be cached", %{i: i} do
    {run, _} = run(i, agent(), "m1", %{"prompt" => "x", "effect" => "idempotent_mutation"})
    assert_receive {:reply, ^run, {:error, %{code: :cache_requires_read_only_or_billable}}}

    assert {:error, %{reason: :cache_requires_read_only_or_billable}} =
             Loom.submit(
               i,
               @context,
               Loom.Workflow.submission(
                 Loom.Workflow.new("charge",
                   definition_version: "1",
                   policy_version: "1",
                   limits: @limits
                 )
                 |> Loom.Workflow.operation("charge", "shop.charge", "1",
                   cache: %{ttl_ms: 60_000}
                 ),
                 "c",
                 "c",
                 %{}
               )
             )
  end

  test "a step completes from the cache by its key paths, and clearing empties it", %{i: i} do
    d = summarize(%{ttl_ms: 60_000, key: [["workflow", "doc"]]})
    {first, _} = run(i, d, "s1", %{"doc" => "a", "trace" => "1"})
    assert_receive {:ran, ^first}

    # Same document, other unrelated input: no attempt, same output.
    {second, done} = run(i, d, "s2", %{"doc" => "a", "trace" => "2"})
    refute_received {:ran, ^second}
    [step] = done.steps
    assert step.output == %{"summary" => "summary of a"}
    assert step.cached_from == %{workflow_id: first, step_id: "summarize"}
    assert step.attempt_count == 0

    {third, _} = run(i, d, "s3", %{"doc" => "b"})
    assert_receive {:ran, ^third}

    assert {:ok, %{cleared: 2}} =
             Loom.clear_step_cache(i, @context, "step:llm.summarize@1")

    {fourth, _} = run(i, d, "s4", %{"doc" => "a"})
    assert_receive {:ran, ^fourth}
  end
end
