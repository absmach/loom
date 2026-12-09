# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomJournalTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, %{actor: %{authority_ref: "grant"}}, _, _), do: :allow
    def authorize(_, _, _, _), do: :deny
  end

  # An agent-like operation: four journaled calls. The workflow input picks how the
  # first attempt dies. Each real provider call is counted in ETS and reported.
  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      run(envelope, options)
    catch
      {:send_only, result} -> result
    end

    defp run(envelope, %{owner: owner, table: table} = options) do
      mode = envelope.input["workflow"]["mode"]
      first? = envelope.generation == 1
      call = fn key -> provider(owner, table, key, envelope.generation) end

      plan_input = if mode == "diverge" and not first?, do: %{"v" => 2}, else: %{"v" => 1}

      if mode in ~w(reconcile_done reconcile_fresh reconcile_unknown failfast),
        do: throw({:send_only, send_only(envelope, options, mode, first?, call)})

      with {:ok, _} <-
             Loom.Journal.step(options, "plan", :billable, plan_input, fn -> call.("plan") end),
           {:ok, _} <-
             Loom.Journal.step(options, "search/0", :read_only, fn -> call.("search/0") end),
           {:ok, _} <-
             Loom.Journal.step(options, "search/1", :read_only, fn ->
               if first? and mode == "crash_in_read", do: raise("lost during search")
               call.("search/1")
             end) do
        if first? and mode in ["crash_after_three", "diverge"], do: raise("worker lost")

        if mode == "key" do
          # An idempotent charge whose worker dies after the API call: the key lets
          # the replacement repeat the call without a second effect.
          {:ok, _} =
            Loom.Journal.step(options, "charge", :idempotent_mutation, fn %{idempotency_key: key} ->
              send(owner, {:idempotency_key, key, envelope.generation})
              if first?, do: raise("lost after the charge"), else: {:ok, %{"charged" => true}}
            end)
        end

        {:ok, answer} =
          Loom.Journal.step(options, "answer", :billable, fn ->
            if first? and mode in ["crash_in_billable", "strict"],
              do: raise("lost during model call")

            call.("answer")
          end)

        Loom.Operation.result(envelope, :completed, %{"answer" => answer})
      else
        {:error, error} ->
          Loom.Operation.result(envelope, :failed, %{"journal" => inspect(error)})
      end
    end

    # One uncertain mutation (an email) whose first attempt dies mid-call. The
    # reconcile check answers what the mode says.
    defp send_only(envelope, options, mode, first?, call) do
      reconcile = fn %{idempotency_key: "loom_" <> _} ->
        case mode do
          "reconcile_done" -> {:completed, %{"value" => "found"}}
          "reconcile_fresh" -> :not_started
          _ -> :unknown
        end
      end

      reply =
        Loom.Journal.step(
          options,
          "send",
          :uncertain_mutation,
          :null,
          fn ->
            if first?, do: raise("lost while sending")
            call.("send")
          end,
          reconcile: reconcile
        )

      case reply do
        {:ok, sent} ->
          Loom.Operation.result(envelope, :completed, %{"sent" => sent})

        # The agent learns the email may have been sent, and decides.
        {:error, %{"reason" => "outcome_unknown"} = unknown} ->
          Loom.Operation.result(envelope, :completed, %{"uncertain" => unknown})
      end
    end

    defp provider(owner, table, key, generation) do
      :ets.update_counter(table, key, 1, {key, 0})
      send(owner, {:provider_call, key, generation})
      {:ok, %{"value" => key}}
    end
  end

  defmodule Plain do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      reply = Loom.Journal.step(options, "x", :read_only, fn -> {:ok, 1} end)
      Loom.Operation.result(envelope, :completed, %{"reply" => inspect(reply)})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "journal"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  setup do
    table = :ets.new(:provider_calls, [:public])

    agent = %{
      module: Agent,
      options: %{owner: self(), table: table},
      effect: :billable,
      journaled: true
    }

    plain = %{module: Plain, options: %{}, effect: :read_only}
    # The previous default: an open model call suspends for a person.
    strict = Map.put(agent, :recovery, %{billable: :suspend})
    reconcile = Map.put(agent, :recovery, %{uncertain: :reconcile})
    failfast = Map.put(agent, :recovery, %{on_unresolved: :fail})
    suspending = Map.put(agent, :recovery, %{on_unresolved: :suspend})

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"agent.research", "1"} => agent,
           {"agent.strict", "1"} => strict,
           {"agent.reconcile", "1"} => reconcile,
           {"agent.failfast", "1"} => failfast,
           {"agent.suspending", "1"} => suspending,
           {"plain.op", "1"} => plain
         }}
      )

    %{i: i, table: table}
  end

  defp definition(operation) do
    Loom.Workflow.new("research",
      definition_version: "1",
      policy_version: "1",
      limits: %{
        max_steps: 8,
        max_attempts: 3,
        max_duration_ms: 60_000,
        max_output_bytes: 4096,
        max_cost_microunits: 0
      }
    )
    |> Loom.Workflow.operation("research", operation, "1")
  end

  defp run(i, mode, operation \\ "agent.research", id \\ nil) do
    command =
      Loom.Workflow.submission(definition(operation), id || mode, id || mode, %{"mode" => mode})

    {:ok, %{workflow_id: id}} = Loom.submit(i, @context, command)
    id
  end

  defp calls(table, key), do: Enum.find_value(:ets.lookup(table, key), 0, fn {_, n} -> n end)

  test "a lost worker after three calls is replaced and the calls are not repeated", %{
    i: i,
    table: t
  } do
    id = run(i, "crash_after_three")
    {:ok, snapshot} = Loom.Testing.await_status(i, @context, id, :completed)

    assert Enum.map(~w(plan search/0 search/1 answer), &calls(t, &1)) == [1, 1, 1, 1]
    refute_received {:provider_call, "plan", 2}

    [first, second] = hd(snapshot.steps).attempts |> Enum.sort_by(& &1.number)
    assert first.status == :failed and second.status == :completed
    assert first.retry.status == :automatic_retry and first.retry.reason == :worker_lost
    assert first.retry.delay_ms == 0

    {:ok, %{entries: entries}} = Loom.journal(i, @context, id, "research")

    assert Enum.map(entries, &{&1.key, &1.status, &1.reused_count}) == [
             {"answer", :completed, 0},
             {"plan", :completed, 1},
             {"search/0", :completed, 1},
             {"search/1", :completed, 1}
           ]

    {:ok, events} = Loom.events(i, @context, id)

    assert Enum.any?(events.events, fn e ->
             e.type == "operation_retry_scheduled" and e.data["reason"] == "worker_lost"
           end)
  end

  test "an open read-only call is run again by the replacement attempt", %{i: i, table: t} do
    id = run(i, "crash_in_read")
    {:ok, _} = Loom.Testing.await_status(i, @context, id, :completed)
    assert calls(t, "plan") == 1 and calls(t, "search/0") == 1
    assert calls(t, "search/1") == 1
    assert_received {:provider_call, "search/1", 2}
  end

  test "a model call lost mid-flight is run again by the replacement attempt", %{i: i, table: t} do
    id = run(i, "crash_in_billable")
    {:ok, snapshot} = Loom.Testing.await_status(i, @context, id, :completed)
    assert calls(t, "answer") == 1 and calls(t, "plan") == 1
    [first, second] = hd(snapshot.steps).attempts |> Enum.sort_by(& &1.number)
    assert first.retry.reason == :worker_lost and second.status == :completed
    {:ok, %{entries: entries}} = Loom.journal(i, @context, id, "research")
    assert %{status: :completed, effect: :billable} = Enum.find(entries, &(&1.key == "answer"))
  end

  test "with recovery billable: :suspend an open model call suspends the run", %{i: i, table: t} do
    id = run(i, "strict", "agent.strict")
    {:ok, snapshot} = Loom.Testing.await_status(i, @context, id, :suspended)
    assert [%{status: :uncertain}] = hd(snapshot.steps).attempts
    assert calls(t, "answer") == 0
    {:ok, %{entries: entries}} = Loom.journal(i, @context, id, "research")
    assert %{status: :open, effect: :billable} = Enum.find(entries, &(&1.key == "answer"))
  end

  test "a changed input for a recorded key is a divergence, not a silent reuse", %{i: i, table: t} do
    id = run(i, "diverge")
    {:ok, snapshot} = Loom.Testing.await_status(i, @context, id, :failed)
    attempt = hd(snapshot.steps).attempts |> Enum.max_by(& &1.number)
    {:ok, evidence} = Loom.attempt(i, @context, id, "research", attempt.attempt_id)
    assert inspect(evidence.output) =~ "journal_divergence"
    assert calls(t, "plan") == 1
  end

  test "an operation not registered as journaled cannot journal", %{i: i} do
    id = run(i, "plain", "plain.op")
    {:ok, snapshot} = Loom.Testing.await_status(i, @context, id, :completed)
    assert hd(snapshot.steps).output["reply"] =~ "journal_not_enabled"
    assert {:ok, %{entries: []}} = Loom.journal(i, @context, id, "research")
  end

  test "a call's idempotency key is the same on every attempt", %{i: i} do
    id = run(i, "key")
    {:ok, _} = Loom.Testing.await_status(i, @context, id, :completed)
    assert_received {:idempotency_key, "loom_" <> _ = key, 1}
    assert_received {:idempotency_key, ^key, 2}
    assert byte_size(key) == 45
  end

  test "recovery policies are validated with the registration" do
    base = %{module: Plain, options: %{}, effect: :billable, journaled: true}

    for bad <- [
          Map.put(base, :recovery, %{billable: :maybe}),
          Map.put(base, :recovery, %{other: :retry}),
          %{base | journaled: false} |> Map.put(:recovery, %{billable: :retry})
        ] do
      assert {:error, _} =
               Loom.start_link(
                 id: "bad-#{System.unique_integer([:positive])}",
                 storage: :ets,
                 operations: %{{"x", "1"} => bad}
               )
    end
  end

  test "a reconcile check that finds the effect records it without repeating the call", %{
    i: i,
    table: t
  } do
    id = run(i, "reconcile_done", "agent.reconcile")
    {:ok, snapshot} = Loom.Testing.await_status(i, @context, id, :completed)
    assert hd(snapshot.steps).output == %{"sent" => %{"value" => "found"}}
    assert calls(t, "send") == 0
    {:ok, %{entries: [entry]}} = Loom.journal(i, @context, id, "research")
    assert %{key: "send", status: :completed, effect: :uncertain_mutation} = entry
  end

  test "a reconcile check that knows the effect never started runs the call", %{i: i, table: t} do
    id = run(i, "reconcile_fresh", "agent.reconcile")
    {:ok, snapshot} = Loom.Testing.await_status(i, @context, id, :completed)
    assert hd(snapshot.steps).output == %{"sent" => %{"value" => "send"}}
    assert calls(t, "send") == 1
  end

  test "an effect nothing can settle is returned to the code by default, never repeated", %{
    i: i,
    table: t
  } do
    # Default recovery: the open entry goes to the replacement attempt, the
    # inconclusive check leaves it unknown, and the code receives that.
    for {mode, op} <- [
          {"reconcile_unknown", "agent.research"},
          {"reconcile_unknown", "agent.reconcile"}
        ] do
      id = run(i, mode, op, mode <> "-" <> op)
      {:ok, snapshot} = Loom.Testing.await_status(i, @context, id, :completed)

      assert %{"uncertain" => %{"reason" => "outcome_unknown", "idempotency_key" => "loom_" <> _}} =
               hd(snapshot.steps).output

      {:ok, %{entries: [entry]}} = Loom.journal(i, @context, id, "research")
      assert %{key: "send", status: :uncertain, effect: :uncertain_mutation} = entry
    end

    assert calls(t, "send") == 0
  end

  test "on_unresolved: :suspend keeps the run for a person", %{i: i, table: t} do
    id = run(i, "reconcile_unknown", "agent.suspending")
    {:ok, _} = Loom.Testing.await_status(i, @context, id, :suspended)
    assert calls(t, "send") == 0
  end

  test "on_unresolved: :fail fails the step instead of suspending the run", %{i: i, table: t} do
    id = run(i, "failfast", "agent.failfast")
    {:ok, snapshot} = Loom.Testing.await_status(i, @context, id, :failed)
    assert hd(snapshot.steps).status == :failed
    assert calls(t, "send") == 0
    {:ok, %{entries: [entry]}} = Loom.journal(i, @context, id, "research")
    assert entry.status == :open
  end
end
