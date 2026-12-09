# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomAutomaticRetryTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, %{actor: %{authority_ref: "grant"}}, _, _), do: :allow
    def authorize(_, _, _, _), do: :deny
  end

  # The workflow input selects how many leading attempts fail and how they fail.
  defmodule Flaky do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:attempt, envelope.generation, System.system_time(:millisecond)})
      mode = envelope.input["workflow"]["mode"]
      failures = envelope.input["workflow"]["failures"]

      cond do
        envelope.generation > failures ->
          Loom.Operation.result(envelope, :completed, %{"generation" => envelope.generation},
            receipt_ref: "receipt"
          )

        mode == "uncertain" ->
          Loom.Operation.result(envelope, :uncertain, %{})

        mode == "final" ->
          Loom.Operation.result(envelope, :failed, %{"reason" => "invalid"}, retryable: false)

        # A provider rejected the call before charging and asked for a pause.
        mode == "rate_limited" ->
          Loom.Operation.result(envelope, :failed, %{"reason" => "429"},
            receipt_ref: "provider-#{envelope.generation}",
            usage_microunits: 0,
            retry_after_ms: 80
          )

        mode == "costly" ->
          Loom.Operation.result(envelope, :failed, %{"reason" => "500"},
            receipt_ref: "provider-#{envelope.generation}",
            usage_microunits: 100
          )

        true ->
          Loom.Operation.result(envelope, :failed, %{"reason" => "transient"})
      end
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "retry"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  defp start(effect, name, extra \\ %{}, options \\ []) do
    entry = Map.merge(%{module: Flaky, options: %{owner: self()}, effect: effect}, extra)

    start_supervised!(
      {Loom,
       [
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{{"fixture.flaky", "1"} => entry}
       ] ++ options},
      id: name
    )
  end

  defp billable(name),
    do:
      start(:billable, name, %{automatic_retry: true, reserve_microunits: 100},
        budget_microunits: 1_000_000
      )

  defp definition(retry, max_attempts \\ 3, max_cost \\ 0) do
    Loom.Workflow.new("flaky",
      definition_version: "1",
      policy_version: "1",
      limits: %{
        max_steps: 8,
        max_attempts: max_attempts,
        max_duration_ms: 60_000,
        max_output_bytes: 4096,
        max_cost_microunits: max_cost
      }
    )
    |> Loom.Workflow.operation("call", "fixture.flaky", "1", retry: retry)
  end

  defp submit(instance, definition, id, input) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(instance, @context, Loom.Workflow.submission(definition, id, id, input))

    run
  end

  defp attempts(snapshot), do: hd(snapshot.steps).attempts |> Enum.sort_by(& &1.number)

  test "a definite failure retries with backoff until a later attempt completes" do
    i = start(:read_only, :success)
    policy = %{max_attempts: 3, initial_delay_ms: 50, backoff_factor: 2, max_delay_ms: 1_000}
    run = submit(i, definition(policy), "succeeds", %{"mode" => "failed", "failures" => 2})

    {:ok, snapshot} = Loom.Testing.await_status(i, @context, run, :completed)
    assert_receive {:attempt, 1, first}
    assert_receive {:attempt, 2, second}
    assert_receive {:attempt, 3, third}
    assert second - first >= 50
    assert third - second >= 100

    [a1, a2, a3] = attempts(snapshot)
    assert {a1.status, a2.status, a3.status} == {:failed, :failed, :completed}
    assert a1.retry.status == :automatic_retry
    assert a1.retry.delay_ms == 50 and a1.retry.next_attempt == 2 and a1.retry.max_attempts == 3
    assert a2.retry.delay_ms == 100
    assert a3.retry == %{status: :original}

    {:ok, events} = Loom.events(i, @context, run)
    scheduled = Enum.filter(events.events, &(&1.type == "operation_retry_scheduled"))
    assert Enum.map(scheduled, & &1.data["next_attempt"]) == [2, 3]
  end

  # A journaled step whose worker dies on its first attempts.
  defmodule Dying do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      {:ok, _} =
        Loom.Journal.step(options, "paid", :billable, :null, fn ->
          send(owner, {:paid, envelope.task_id})
          {:ok, 1}
        end)

      if envelope.generation <= envelope.input["workflow"]["failures"], do: raise("worker lost")
      Loom.Operation.result(envelope, :completed, %{}, receipt_ref: "receipt")
    end
  end

  test "max_steps counts steps, not the attempts that repeat one" do
    i = start(:read_only, :repeats)
    tight = &put_in(&1.limits.max_steps, 2)

    retried =
      definition(%{max_attempts: 3, initial_delay_ms: 1, max_delay_ms: 10})
      |> Loom.Workflow.operation("then", "fixture.flaky", "1", dependencies: ["call"])
      |> tight.()

    # "call" and "then" each fail twice.
    run = submit(i, put_retry(retried, "then"), "retried", %{"mode" => "failed", "failures" => 2})
    {:ok, snapshot} = Loom.Testing.await_status(i, @context, run, :completed)
    assert Enum.map(snapshot.steps, & &1.attempt_count) == [3, 3]

    j = start(:billable, :dying, %{module: Dying, journaled: true})

    lost =
      definition(nil)
      |> Map.put(:steps, [])
      |> Loom.Workflow.operation("call", "fixture.flaky", "1")
      |> Loom.Workflow.operation("then", "fixture.flaky", "1", dependencies: ["call"])
      |> tight.()

    run = submit(j, lost, "lost", %{"failures" => 2})
    {:ok, snapshot} = Loom.Testing.await_status(j, @context, run, :completed)
    assert Enum.map(snapshot.steps, & &1.attempt_count) == [3, 3]
    for _ <- 1..2, do: assert_receive({:paid, _})
    refute_received {:paid, _}

    # One step still starts at most max_attempts times.
    run = submit(j, lost, "hopeless", %{"failures" => 9})
    {:ok, snapshot} = Loom.Testing.await_status(j, @context, run, :failed)
    assert hd(snapshot.steps).attempt_count == 3
  end

  defp put_retry(definition, id) do
    policy = hd(definition.steps).retry

    steps =
      Enum.map(definition.steps, &if(&1.id == id, do: Map.put(&1, :retry, policy), else: &1))

    %{definition | steps: steps}
  end

  test "the run fails once the policy's attempts are exhausted" do
    i = start(:idempotent_mutation, :exhausted)

    run =
      submit(i, definition(%{max_attempts: 2, initial_delay_ms: 0}), "exhausted", %{
        "mode" => "failed",
        "failures" => 5
      })

    {:ok, snapshot} = Loom.Testing.await_status(i, @context, run, :failed)

    assert [%{status: :failed, retry: %{status: :automatic_retry}}, %{status: :failed} = last] =
             attempts(snapshot)

    assert last.retry == %{status: :original}
    refute_received {:attempt, 3, _}
  end

  test "retryable false and uncertain outcomes never retry automatically" do
    i = start(:read_only, :final)
    policy = %{max_attempts: 3, initial_delay_ms: 0}

    final = submit(i, definition(policy), "final", %{"mode" => "final", "failures" => 5})
    {:ok, snapshot} = Loom.Testing.await_status(i, @context, final, :failed)
    assert [%{status: :failed, retry: %{status: :original}}] = attempts(snapshot)

    unknown = submit(i, definition(policy), "unknown", %{"mode" => "uncertain", "failures" => 5})
    {:ok, snapshot} = Loom.Testing.await_status(i, @context, unknown, :suspended)
    assert [%{status: :uncertain}] = attempts(snapshot)
  end

  test "cancellation during backoff stops the step without another attempt" do
    i = start(:read_only, :cancel)

    run =
      submit(i, definition(%{max_attempts: 3, initial_delay_ms: 30_000}), "cancel", %{
        "mode" => "failed",
        "failures" => 5
      })

    assert_receive {:attempt, 1, _}
    {:ok, waiting} = await_step(i, run, :retry_waiting)
    command = Loom.Workflow.cancellation(waiting, "stop-backoff", "No longer needed")
    {:ok, _} = Loom.cancel(i, @context, command)
    {:ok, snapshot} = Loom.Testing.await_status(i, @context, run, :cancelled)
    assert hd(snapshot.steps).status == :cancelled
    assert length(attempts(snapshot)) == 1
    refute_received {:attempt, 2, _}
  end

  test "submission rejects retry on billable and uncertain operations" do
    for effect <- [:billable, :uncertain_mutation] do
      i = start(effect, effect)
      command = Loom.Workflow.submission(definition(%{max_attempts: 2}), "reject", "reject", %{})

      assert {:error, %{reason: :retry_effect_not_permitted, path: [:steps, "call", :retry]}} =
               Loom.submit(i, @context, command)
    end
  end

  defp await_step(i, run, status, tries \\ 200) do
    {:ok, snapshot} = Loom.get(i, @context, run)

    cond do
      hd(snapshot.steps).status == status -> {:ok, snapshot}
      tries == 0 -> {:error, hd(snapshot.steps).status}
      true -> Process.sleep(10) && await_step(i, run, status, tries - 1)
    end
  end

  test "a host-approved billable call retries after the provider's Retry-After" do
    i = billable(:rate_limited)
    policy = %{max_attempts: 3, initial_delay_ms: 0}

    run =
      submit(i, definition(policy, 3, 1_000), "rate-limited", %{
        "mode" => "rate_limited",
        "failures" => 1
      })

    {:ok, snapshot} = Loom.Testing.await_status(i, @context, run, :completed)
    assert_receive {:attempt, 1, first}
    assert_receive {:attempt, 2, second}
    assert second - first >= 80
    [a1, a2] = attempts(snapshot)
    assert a1.retry.status == :automatic_retry and a1.retry.delay_ms == 80
    assert a1.budget.status == :settled and a2.status == :completed
  end

  test "a billable failure with unknown usage stays final" do
    i = billable(:unknown_usage)

    run =
      submit(i, definition(%{max_attempts: 3, initial_delay_ms: 0}, 3, 1_000), "unknown", %{
        "mode" => "failed",
        "failures" => 5
      })

    {:ok, snapshot} = Loom.Testing.await_status(i, @context, run, :failed)
    assert [%{status: :failed, retry: %{status: :original}}] = attempts(snapshot)
  end

  test "billable retries stop when the workflow budget cannot cover another attempt" do
    i = billable(:budget)

    run =
      submit(i, definition(%{max_attempts: 3, initial_delay_ms: 0}, 3, 150), "budget", %{
        "mode" => "costly",
        "failures" => 5
      })

    {:ok, snapshot} = Loom.Testing.await_status(i, @context, run, :failed)
    [first, second] = attempts(snapshot)
    assert first.retry.status == :automatic_retry and first.budget.status == :settled
    assert second.budget.status == :denied
    assert_receive {:attempt, 1, _}
    refute_received {:attempt, 2, _}
  end

  test "billable retry needs host consent and consent is rejected on uncertain mutations" do
    i = start(:billable, :no_consent, %{reserve_microunits: 100}, budget_microunits: 1_000)
    command = Loom.Workflow.submission(definition(%{max_attempts: 2}, 2, 1_000), "x", "x", %{})

    assert {:error, %{reason: :retry_effect_not_permitted}} = Loom.submit(i, @context, command)

    entry = %{module: Flaky, options: %{}, effect: :uncertain_mutation, automatic_retry: true}

    assert {:error, _} =
             start_supervised(
               {Loom,
                id: Loom.PostgresTestStorage.id(),
                storage: Loom.PostgresTestStorage.storage(),
                operations: %{{"fixture.flaky", "1"} => entry}},
               id: :invalid_consent
             )
  end
end
