# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomJournalRetryTest do
  # A journaled call with its own retry policy runs again after it raises,
  # without repeating the step's other calls or using up the step's attempts.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # Counts each run of "before" and of the flaky call (index 1 and 2), and fails
  # the flaky call until it has run `fail` times.
  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, %{counters: c, owner: owner} = options) do
      input = envelope.input["workflow"]
      send(owner, {:attempt, envelope.attempt_id})
      if input["check"], do: check(envelope, options), else: run(envelope, options, c, input)
    end

    defp run(envelope, options, c, input) do
      {:ok, _} =
        Loom.Journal.step(options, "before", :read_only, :null, fn ->
          :counters.add(c, 1, 1)
          {:ok, "done"}
        end)

      retry = Map.new(input["retry"], fn {k, v} -> {String.to_existing_atom(k), v} end)

      reply =
        Loom.Journal.step(
          options,
          "flaky",
          :idempotent_mutation,
          :null,
          fn ->
            :counters.add(c, 2, 1)

            cond do
              :counters.get(c, 2) > input["fail"] -> {:ok, "sent"}
              ms = input["asked_ms"] -> raise(Loom.Journal.RetryAfter, retry_after_ms: ms)
              true -> raise("provider down")
            end
          end,
          retry: retry,
          wait_ms: input["wait_ms"]
        )

      Loom.Operation.result(envelope, :completed, %{"flaky" => inspect_reply(reply)})
    end

    # Each malformed policy, and a good one on an uncertain mutation, is refused.
    defp check(envelope, options) do
      cases = [
        {:idempotent_mutation, %{max_attempts: 0}},
        {:idempotent_mutation, %{max_attempts: 2, backoff_factor: 0.5}},
        {:idempotent_mutation, %{max_attempts: 2, initial_delay_ms: 100, max_delay_ms: 10}},
        {:idempotent_mutation, %{max_attempts: 2, jitter: true}},
        {:uncertain_mutation, %{max_attempts: 2}}
      ]

      codes =
        for {{effect, policy}, n} <- Enum.with_index(cases) do
          {:error, %{code: code}} =
            Loom.Journal.step(options, "bad-#{n}", effect, :null, fn -> {:ok, 1} end,
              retry: policy
            )

          Atom.to_string(code)
        end

      Loom.Operation.result(envelope, :completed, %{"codes" => codes})
    end

    defp inspect_reply({:ok, value}), do: value
    defp inspect_reply({:error, %{"reason" => reason, "tries" => tries}}), do: [reason, tries]
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "retry"},
    actor: %{id: "ops", authority_ref: "grant"}
  }

  setup do
    counters = :counters.new(2, [])

    spec = [
      id: Loom.PostgresTestStorage.id(),
      storage: Loom.PostgresTestStorage.storage(),
      authorization: %{module: Policy, options: %{}},
      operations: %{
        {"agent", "1"} => %{
          module: Agent,
          options: %{counters: counters, owner: self()},
          effect: :read_only,
          journaled: true
        }
      }
    ]

    %{spec: spec, counters: counters, i: start(spec)}
  end

  defp start(spec), do: start_supervised!(Supervisor.child_spec({Loom, spec}, id: :retry))

  defp submit(i, id, input) do
    d =
      Loom.Workflow.new("retry",
        definition_version: "1",
        policy_version: "1",
        # One attempt: the call's retries must not need the step's.
        limits: %{
          max_steps: 2,
          max_attempts: 1,
          max_duration_ms: 3_600_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("agent", "agent", "1")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, input))

    run
  end

  defp entry(i, run, key) do
    {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "agent")
    Enum.find(entries, &(&1.key == key))
  end

  test "a call that raises runs again here after short waits", %{i: i, counters: c} do
    retry = %{"max_attempts" => 4, "initial_delay_ms" => 20, "backoff_factor" => 2}
    run = submit(i, "short", %{"retry" => retry, "fail" => 2, "wait_ms" => 10_000})
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"flaky" => "sent"}
    assert {:counters.get(c, 1), :counters.get(c, 2)} == {1, 3}

    assert %{status: :completed, tries: 2, last_error: %{"message" => "provider down"}} =
             entry(i, run, "flaky")

    assert_receive {:attempt, _}
    refute_receive {:attempt, _}, 100
  end

  test "a call waits as long as the provider asked, past the policy's longest delay", c do
    retry = %{"max_attempts" => 2, "initial_delay_ms" => 10, "max_delay_ms" => 20}
    input = %{"retry" => retry, "fail" => 1, "wait_ms" => 10_000, "asked_ms" => 700}
    began = System.monotonic_time(:millisecond)
    run = submit(c.i, "asked", input)
    {:ok, _} = Loom.Testing.await_status(c.i, @context, run, :completed, timeout: 10_000)
    assert System.monotonic_time(:millisecond) - began >= 700
    assert :counters.get(c.counters, 2) == 2

    assert %{last_error: %{"type" => "Loom.Journal.RetryAfter", "message" => message}} =
             entry(c.i, run, "flaky")

    assert message =~ "try again later"
  end

  test "a call out of tries is a failure the code handles", %{i: i, counters: c} do
    retry = %{"max_attempts" => 3, "initial_delay_ms" => 10}
    run = submit(i, "exhausted", %{"retry" => retry, "fail" => 100, "wait_ms" => 10_000})
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"flaky" => ["retries_exhausted", 3]}
    assert :counters.get(c, 2) == 3

    assert %{status: :failed, result: %{"error" => %{"type" => "RuntimeError"}}} =
             entry(i, run, "flaky")
  end

  test "a long backoff frees the worker and the step resumes for the next try", %{
    i: i,
    counters: c
  } do
    retry = %{"max_attempts" => 3, "initial_delay_ms" => 600}
    run = submit(i, "long", %{"retry" => retry, "fail" => 1, "wait_ms" => 0})

    Enum.find_value(1..200, fn _ ->
      {:ok, s} = Loom.get(i, @context, run)
      hd(s.steps).status == :sleeping || (Process.sleep(10) && nil)
    end) || flunk("never slept")

    assert %{status: :open, tries: 1, retry_at_unix_ms: at} = entry(i, run, "flaky")
    assert is_integer(at)
    assert %{kind: :retry, status: :waiting} = entry(i, run, "flaky#retry")

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"flaky" => "sent"}
    # The earlier call was replayed, not run again; two attempts, one yielded.
    assert {:counters.get(c, 1), :counters.get(c, 2)} == {1, 2}
    assert_receive {:attempt, a1}
    assert_receive {:attempt, a2}
    assert a1 != a2
  end

  @tag :postgres
  test "a call waiting out its backoff runs again after a restart", c do
    retry = %{"max_attempts" => 3, "initial_delay_ms" => 1500}
    run = submit(c.i, "restart", %{"retry" => retry, "fail" => 1, "wait_ms" => 0})

    Enum.find_value(1..200, fn _ ->
      {:ok, s} = Loom.get(c.i, @context, run)
      hd(s.steps).status == :sleeping || (Process.sleep(10) && nil)
    end) || flunk("never slept")

    :ok = stop_supervised(:retry)
    i = start(c.spec)
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 15_000)
    assert hd(done.steps).output == %{"flaky" => "sent"}
    assert {:counters.get(c.counters, 1), :counters.get(c.counters, 2)} == {1, 2}
    assert %{status: :completed, tries: 1} = entry(i, run, "flaky")
  end

  test "a retry policy is refused on uncertain mutations and when malformed", %{i: i} do
    run = submit(i, "refused", %{"check" => true})
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"codes" => List.duplicate("invalid_retry_policy", 5)}
  end
end
