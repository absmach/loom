# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomSDKTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(action, %{actor: %{authority_ref: "grant"}}, resource, %{policy: table}) do
      case {:ets.lookup(table, action), action, resource} do
        {[{_, :deny}], _, _} -> :deny
        {_, :gate_decision, %{command: %{receipt_ref: "receipt"}}} -> :allow
        {_, :gate_decision, _} -> :deny
        _ -> :allow
      end
    end

    def authorize(_, _, _, _), do: :deny
  end

  defmodule Operation do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      if envelope.input["workflow"]["mode"] == "activity" and
           envelope.operation == "fixture.draft" do
        send(owner, {:activity_worker, self(), envelope.attempt_id})
        activity_loop(options)
      end

      if envelope.input["workflow"]["mode"] == "delayed" and envelope.operation == "fixture.draft" do
        send(owner, {:worker, self()})
        receive do: (:finish -> :ok)
      end

      output =
        case envelope.operation do
          "fixture.draft" ->
            %{"draft" => "draft-v1"}

          "fixture.review" ->
            %{"candidate" => envelope.input["dependencies"]["draft"], "approved" => true}
        end

      outcome =
        if envelope.input["workflow"]["mode"] == "uncertain" or
             (envelope.input["workflow"]["mode"] == "retryable" and
                envelope.operation == "fixture.draft" and not Map.has_key?(envelope, :retry_of)),
           do: :uncertain,
           else: :completed

      Loom.Operation.result(envelope, outcome, output)
    end

    def cancel(envelope, %{command_id: id}, %{owner: owner}) do
      send(owner, {:cancel_effect, id})
      Loom.Operation.result(envelope, :cancelled, %{"stopped" => true}, receipt_ref: "receipt")
    end

    def inspect(envelope, _) do
      outcome =
        if envelope.input["workflow"]["mode"] == "retryable",
          do: :safely_retryable,
          else: :completed

      Loom.Operation.result(envelope, outcome, %{"verified" => true}, receipt_ref: "receipt")
    end

    defp activity_loop(options) do
      receive do
        {:emit, owner, text} ->
          send(
            owner,
            {:emitted,
             Loom.Activity.emit(options, %{
               schema_version: 1,
               kind: :log,
               level: :info,
               text: text
             })}
          )

          activity_loop(options)

        :finish ->
          :ok
      end
    end
  end

  test "approval timing follows authoritative transitions and replay does not extend waits", %{
    instance: i,
    context: c
  } do
    for {action, final_status} <- [
          {:approve, :completed},
          {:reject, :rejected},
          {:cancel, :cancelled}
        ] do
      command = Loom.Workflow.submission(Loom.Testing.fixture(), "wait-#{action}", "wait", %{})
      {:ok, %{workflow_id: id}} = Loom.submit(i, c, command)
      {:ok, run} = Loom.Testing.await_status(i, c, id, :waiting_for_approval)
      {:ok, page} = Loom.attempts(i, c, id)
      gate = Enum.find(page.rows, &(&1.kind == :gate))
      wait = gate.approval_wait
      assert wait.state == :open
      assert is_integer(wait.started_at_unix_ms)
      assert wait.finished_at_unix_ms == :null
      assert wait.duration_ms == :null
      assert wait.earlier_history_unknown == false
      {:ok, events} = Loom.events(i, c, id)
      start_event = Enum.find(events.events, &(&1.sequence == wait.start_revision))
      assert start_event.at_unix_ms == wait.started_at_unix_ms
      {:ok, same_run} = Loom.get(i, c, id)
      assert same_run.revision == run.revision

      {command, submit} =
        if action == :cancel do
          {Loom.Workflow.cancellation(run, "end-#{action}", "Timing test"), &Loom.cancel/3}
        else
          {:ok, command} =
            Loom.Workflow.decision(run, "accept", "end-#{action}", action, "receipt")

          {command, &Loom.decide_gate/3}
        end

      {:ok, receipt} = submit.(i, c, command)
      {:ok, _} = Loom.Testing.await_status(i, c, id, final_status)
      {:ok, closed_page} = Loom.attempts(i, c, id)
      closed = Enum.find(closed_page.rows, &(&1.kind == :gate)).approval_wait
      assert closed.state == :closed
      assert closed.exit_status == final_status
      assert closed.started_at_unix_ms == wait.started_at_unix_ms
      assert closed.duration_ms == closed.finished_at_unix_ms - wait.started_at_unix_ms
      {:ok, events} = Loom.events(i, c, id)
      finish_event = Enum.find(events.events, &(&1.sequence == closed.finish_revision))
      assert finish_event.at_unix_ms == closed.finished_at_unix_ms
      assert {:ok, ^receipt} = submit.(i, c, command)
      {:ok, replayed_page} = Loom.attempts(i, c, id)
      assert Enum.find(replayed_page.rows, &(&1.kind == :gate)).approval_wait == closed
    end
  end

  test "dependency waits end at release, cancellation or observed recovery", %{
    instance: i,
    context: c
  } do
    for {action, status, exit_status} <- [
          {:release, :waiting_for_approval, :ready},
          {:cancel, :cancelled, :cancelled},
          {:recover, :suspended, :uncertain}
        ] do
      command =
        Loom.Workflow.submission(Loom.Testing.fixture(), "dependencies-#{action}", "wait", %{
          "mode" => "delayed"
        })

      {:ok, %{workflow_id: id}} = Loom.submit(i, c, command)
      assert_receive {:worker, worker}, 2000
      {:ok, page} = Loom.attempts(i, c, id)
      waits = Enum.filter(page.step_timings, &Map.has_key?(&1, :dependency_wait))
      assert Enum.map(waits, & &1.step) == ["review", "accept"]
      wait = hd(waits).dependency_wait
      assert wait.state == :open
      assert wait.duration_ms == :null
      assert wait.start_revision == 1
      {:ok, unchanged} = Loom.attempts(i, c, id)

      assert Enum.find(unchanged.step_timings, &Map.has_key?(&1, :dependency_wait)).dependency_wait ==
               wait

      case action do
        :release ->
          send(worker, :finish)

        :recover ->
          Process.exit(:loom_instance.service(i, :loom_capacity_manager), :kill)

        :cancel ->
          {:ok, run} = Loom.get(i, c, id)

          result =
            Loom.cancel(
              i,
              c,
              Loom.Workflow.cancellation(run, "cancel-dependencies", "Timing test")
            )

          if match?({:error, %{code: :stale_revision}}, result) do
            {:ok, fresh} = Loom.get(i, c, id)

            assert {:ok, _} =
                     Loom.cancel(
                       i,
                       c,
                       Loom.Workflow.cancellation(fresh, "cancel-dependencies", "Timing test")
                     )
          else
            assert {:ok, _} = result
          end
      end

      {:ok, _} = Loom.Testing.await_status(i, c, id, status)
      {:ok, closed_page} = Loom.attempts(i, c, id)

      closed =
        Enum.find(closed_page.step_timings, &Map.has_key?(&1, :dependency_wait)).dependency_wait

      assert closed.state == :closed
      assert closed.exit_status == exit_status
      assert closed.started_at_unix_ms == wait.started_at_unix_ms
      assert closed.duration_ms == closed.finished_at_unix_ms - closed.started_at_unix_ms
      {:ok, events} = Loom.events(i, c, id, limit: 100)

      assert Enum.find(events.events, &(&1.sequence == closed.finish_revision)).at_unix_ms ==
               closed.finished_at_unix_ms

      if action == :release do
        gate_wait =
          Enum.find(
            closed_page.step_timings,
            &(&1.step == "accept" and Map.has_key?(&1, :dependency_wait))
          ).dependency_wait

        approval =
          Enum.find(closed_page.step_timings, &Map.has_key?(&1, :approval_wait)).approval_wait

        assert gate_wait.exit_status == :waiting_gate
        assert gate_wait.finished_at_unix_ms == approval.started_at_unix_ms
        assert gate_wait.finish_revision == approval.start_revision
      end
    end
  end

  test "retained attempt paging uses current read authority", %{
    instance: i,
    context: c,
    policy: policy
  } do
    command = Loom.Workflow.submission(Loom.Testing.fixture(), "history", "history", %{})
    {:ok, %{workflow_id: id}} = Loom.submit(i, c, command)
    {:ok, run} = Loom.Testing.await_status(i, c, id, :waiting_for_approval)
    assert {:ok, first} = Loom.attempts(i, c, id, limit: 1)
    assert first.total_attempts == 2
    assert first.total_rows == 3
    assert hd(first.rows).attempt.attempt_id == hd(hd(run.steps).attempts).attempt_id
    assert is_integer(hd(first.rows).attempt.started_at_unix_ms)
    assert {:ok, second} = Loom.attempts(i, c, id, limit: 1, cursor: first.next_cursor)
    assert hd(second.rows).step == "review"
    assert hd(second.step_timings).dependency_wait.state == :closed
    assert {:ok, gate} = Loom.attempts(i, c, id, limit: 1, cursor: second.next_cursor)
    assert hd(gate.rows).attempt == :null
    assert hd(gate.rows).kind == :gate
    assert hd(gate.step_timings).dependency_wait.state == :closed
    assert gate.next_cursor == :null

    assert {:error, %{code: :query_limit_exceeded}} =
             Loom.attempts(i, c, id, attempt_scan_limit: 1)

    assert {:ok, timeline} = Loom.attempts(i, c, id, include_waits: true)
    assert timeline.include_waits
    assert timeline.total_rows == 5
    wait = Enum.find(timeline.rows, &(&1.step == "review" and is_map(&1[:wait]))).wait
    attempt = Enum.find(timeline.rows, &(&1.step == "review" and is_map(&1.attempt))).attempt
    assert wait.attempt_id == attempt.attempt_id
    assert wait.occurrence == 1
    assert wait.state == :closed
    assert {:error, %{code: :invalid_input}} = Loom.attempts(i, c, id, include_waits: "true")
    :ets.insert(policy, {:read, :deny})
    assert {:error, %{code: :forbidden}} = Loom.attempts(i, c, id, include_waits: true)

    assert {:error, %{code: :forbidden}} =
             Loom.attempts(i, c, id, limit: 1, cursor: first.next_cursor)
  end

  test "bulk retry freezes reviewed attempt identities and returns replayable outcomes", %{
    instance: i,
    context: c
  } do
    runs =
      for n <- 1..2 do
        command =
          Loom.Workflow.submission(Loom.Testing.fixture(), "bulk-retry-#{n}", "host", %{
            "mode" => "retryable"
          })

        {:ok, %{workflow_id: id}} = Loom.submit(i, c, command)
        {:ok, snapshot} = Loom.Testing.await_status(i, c, id, :suspended)
        attempt = hd(hd(snapshot.steps).attempts)

        {:ok, _} =
          Loom.reconcile(
            i,
            c,
            Loom.Workflow.reconciliation(snapshot, "draft", attempt.attempt_id, "inspect")
          )

        await_retry(i, c, id)
      end

    command = Loom.Workflow.bulk_retry(runs, "bulk-retry-sdk", "Verified retry-safe evidence")

    assert Enum.map(command.targets, & &1.attempt_id) ==
             Enum.map(runs, & &1.continuation.retry.attempt_id)

    assert {:ok, %{operation: :retry, status: :complete, counts: %{accepted: 2}} = result} =
             Loom.bulk_retry(i, c, command)

    assert {:ok, ^result} = Loom.bulk_result(i, c, command.command_id)

    assert {:ok, ^result} =
             Loom.bulk_retry(i, c, %{command | targets: Enum.reverse(command.targets)})

    assert {:error, %{code: :idempotency_conflict}} =
             Loom.bulk_retry(i, c, %{command | reason: "Changed"})

    assert {:error, %{code: :idempotency_conflict}} =
             Loom.bulk_cancel(
               i,
               c,
               Loom.Workflow.bulk_cancellation(runs, command.command_id, command.reason)
             )

    for run <- runs do
      {:ok, after_retry} = Loom.Testing.await_status(i, c, run.workflow_id, :waiting_for_approval)
      assert hd(after_retry.steps).attempt_count == 2
      assert after_retry.deadline_unix_ms == run.deadline_unix_ms
    end
  end

  defp await_retry(i, c, id, remaining \\ 200)
  defp await_retry(_, _, _, 0), do: flunk("retry-safe evidence did not arrive")

  defp await_retry(i, c, id, remaining) do
    {:ok, run} = Loom.get(i, c, id)

    if run.continuation.retry.eligible,
      do: run,
      else:
        (
          Process.sleep(10)
          await_retry(i, c, id, remaining - 1)
        )
  end

  test "bulk cancellation freezes revisions and returns durable per-run results", %{
    instance: i,
    context: c
  } do
    runs =
      for n <- 1..2 do
        command = Loom.Workflow.submission(Loom.Testing.fixture(), "bulk-#{n}", "host", %{})
        {:ok, %{workflow_id: id}} = Loom.submit(i, c, command)
        {:ok, run} = Loom.Testing.await_status(i, c, id, :waiting_for_approval)
        run
      end

    command = Loom.Workflow.bulk_cancellation(runs, "reviewed-batch", "Stop this selection")

    assert {:ok, %{status: :complete, counts: %{accepted: 2}} = result} =
             Loom.bulk_cancel(i, c, command)

    assert {:ok, ^result} = Loom.bulk_result(i, c, "reviewed-batch")

    assert {:ok, ^result} =
             Loom.bulk_cancel(i, c, %{command | targets: Enum.reverse(command.targets)})

    assert {:error, %{code: :idempotency_conflict}} =
             Loom.bulk_cancel(i, c, %{command | reason: "Different reason"})

    assert {:error, %{code: :invalid_input}} = Loom.bulk_cancel(i, c, %{command | targets: []})

    for run <- runs do
      assert {:ok, _} = Loom.Testing.await_status(i, c, run.workflow_id, :cancelled)
    end
  end

  test "reconciliation inspects a suspended attempt without resuming", %{instance: i, context: c} do
    command =
      Loom.Workflow.submission(Loom.Testing.fixture(), "reconcile", "host", %{
        "mode" => "uncertain"
      })

    {:ok, %{workflow_id: id}} = Loom.submit(i, c, command)
    {:ok, snapshot} = Loom.Testing.await_status(i, c, id, :suspended)
    [attempt] = hd(snapshot.steps).attempts
    command = Loom.Workflow.reconciliation(snapshot, "draft", attempt.attempt_id, "inspect")
    assert {:ok, receipt} = Loom.reconcile(i, c, command)
    assert {:ok, ^receipt} = Loom.reconcile(i, c, command)
    assert {:ok, %{status: :suspended}} = Loom.get(i, c, id)
    assert {:ok, evidence} = Loom.attempt(i, c, id, "draft", attempt.attempt_id)
    assert evidence.reconciliation.status in [:checking, :checked]
    assert evidence.reconciliation.checks == 1
  end

  test "external cancellation exposes a distinct idempotent command", %{instance: i, context: c} do
    command =
      Loom.Workflow.submission(Loom.Testing.fixture(), "external", "host", %{
        "mode" => "uncertain"
      })

    {:ok, %{workflow_id: id}} = Loom.submit(i, c, command)
    {:ok, snapshot} = Loom.Testing.await_status(i, c, id, :suspended)
    [attempt] = hd(snapshot.steps).attempts
    command = Loom.Workflow.effect_cancellation(snapshot, "draft", attempt.attempt_id, "stop")
    assert {:ok, receipt} = Loom.cancel_effect(i, c, command)
    assert_receive {:cancel_effect, "stop"}
    assert {:ok, ^receipt} = Loom.cancel_effect(i, c, command)
    assert {:error, %{code: :idempotency_conflict}} = Loom.reconcile(i, c, command)
    assert {:ok, %{status: :suspended}} = Loom.get(i, c, id)
    assert {:ok, evidence} = Loom.attempt(i, c, id, "draft", attempt.attempt_id)
    assert is_integer(evidence.reconciliation.cancellation_requested_at_unix_ms)
    refute_receive {:cancel_effect, "stop"}
  end

  defmodule RemoteOperation do
    @behaviour Loom.Operation
    def submit(envelope, %{owner: owner}) do
      send(owner, {:submitted, envelope})

      Loom.Operation.result(envelope, :running, 0,
        receipt_ref: "admitted",
        remote_ref: "private-handle"
      )
    end

    def inspect(envelope, %{loom_remote_ref: "private-handle"}) do
      Loom.Operation.result(envelope, :completed, %{"remote" => true},
        receipt_ref: "completed",
        usage_microunits: 25
      )
    end
  end

  test "submit adapters expose acknowledgement without publishing their remote handle", %{
    context: c,
    policy: policy
  } do
    entry = %{
      module: RemoteOperation,
      options: %{owner: self()},
      effect: :idempotent_mutation,
      dispatch: :submit
    }

    i =
      start_supervised!(
        {Loom,
         id: "remote-sdk",
         storage: :ets,
         capacity: %{max_outstanding: 1},
         authorization: %{module: Policy, options: %{policy: policy}},
         operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}}
      )

    {:ok, %{workflow_id: id}} =
      Loom.submit(i, c, Loom.Workflow.submission(Loom.Testing.fixture(), "remote", "host", %{}))

    assert_receive {:submitted, _}
    {:ok, snapshot} = Loom.Testing.await_status(i, c, id, :suspended)
    [attempt] = hd(snapshot.steps).attempts
    assert attempt.submission.status == :acknowledged

    assert attempt.capacity == %{
             status: :held,
             reason: :unresolved_operation,
             limit_at_admission: 1
           }

    {:ok, %{workflow_id: denied}} =
      Loom.submit(i, c, Loom.Workflow.submission(Loom.Testing.fixture(), "full", "full", %{}))

    {:ok, failed} = Loom.Testing.await_status(i, c, denied, :failed)
    assert hd(hd(failed.steps).attempts).capacity.status == :denied
    refute_receive {:submitted, _}

    refute :erlang.term_to_binary(snapshot) =~ "private-handle"

    command =
      Loom.Workflow.reconciliation(snapshot, "draft", attempt.attempt_id, "inspect-remote")

    assert {:ok, _} = Loom.reconcile(i, c, command)
    assert {:ok, %{status: :suspended}} = Loom.get(i, c, id)
  end

  test "budget reservations settle through the public recovery boundary", %{
    context: c,
    policy: policy
  } do
    entry = %{
      module: RemoteOperation,
      options: %{owner: self()},
      effect: :idempotent_mutation,
      dispatch: :submit,
      reserve_microunits: 60
    }

    i =
      start_supervised!(
        {Loom,
         id: "budget-sdk",
         storage: :ets,
         budget_microunits: 100,
         authorization: %{module: Policy, options: %{policy: policy}},
         operations: %{{"fixture.draft", "1"} => entry}}
      )

    fixture = Loom.Testing.fixture()

    fixture = %{
      fixture
      | steps: [hd(fixture.steps)],
        limits: %{fixture.limits | max_cost_microunits: 1000}
    }

    {:ok, %{workflow_id: id}} =
      Loom.submit(i, c, Loom.Workflow.submission(fixture, "budget", "budget", %{}))

    {:ok, snapshot} = Loom.Testing.await_status(i, c, id, :suspended)
    [attempt] = hd(snapshot.steps).attempts
    assert attempt.budget.status == :reserved
    assert attempt.budget.usage_microunits == :null

    range = [
      created_from_unix_ms: snapshot.created_at_unix_ms,
      created_before_unix_ms: snapshot.created_at_unix_ms + 1,
      include_usage: true
    ]

    assert {:ok,
            %{
              usage: %{
                reserved_microunits: 60,
                verified_usage_microunits: :null,
                total_usage_microunits: :null,
                complete: false
              }
            }} = Loom.aggregate(i, c, range)

    assert {:error, %{code: :usage_not_settled}} =
             Loom.Workflow.usage_correction(
               snapshot,
               "draft",
               attempt.attempt_id,
               "refund",
               0,
               "proof",
               "refund"
             )

    command = Loom.Workflow.reconciliation(snapshot, "draft", attempt.attempt_id, "settle-budget")
    assert {:ok, receipt} = Loom.reconcile(i, c, command)

    result =
      Enum.reduce_while(1..100, nil, fn _, _ ->
        {:ok, e} = Loom.attempt(i, c, id, "draft", attempt.attempt_id)

        if e.budget.status == :settled,
          do: {:halt, e},
          else:
            (
              Process.sleep(10)
              {:cont, nil}
            )
      end)

    assert result.budget.usage_microunits == 25

    assert {:ok,
            %{
              usage: %{
                reserved_microunits: 0,
                verified_usage_microunits: 25,
                total_usage_microunits: 25,
                complete: true
              }
            }} = Loom.aggregate(i, c, range)

    refute :erlang.term_to_binary(result) =~ "budget_receipt"
    assert {:ok, ^receipt} = Loom.reconcile(i, c, command)
    assert {:ok, %{status: :suspended}} = Loom.get(i, c, id)
    {:ok, settled} = Loom.get(i, c, id)

    {:ok, correction} =
      Loom.Workflow.usage_correction(
        settled,
        "draft",
        attempt.attempt_id,
        "refund",
        10,
        "private-correction-proof",
        "billing adjustment"
      )

    assert correction.expected_usage_microunits == 25
    assert {:ok, corrected_receipt} = Loom.correct_usage(i, c, correction)
    assert {:ok, ^corrected_receipt} = Loom.correct_usage(i, c, correction)
    assert {:ok, corrected} = Loom.attempt(i, c, id, "draft", attempt.attempt_id)
    assert corrected.budget.usage_microunits == 10
    assert corrected.budget.original_usage_microunits == 25
    assert corrected.budget.correction_count == 1

    assert {:ok,
            %{
              workflows: [],
              aggregate: %{
                usage: %{total_usage_microunits: 10, corrected_count: 1, correction_count: 1}
              }
            }} = Loom.list(i, c, range ++ [after_id: "zz"])

    assert corrected.output == result.output
    refute :erlang.term_to_binary(corrected) =~ "private-correction-proof"
    :ets.insert(policy, {:correct_usage, :deny})
    assert {:error, %{code: :forbidden}} = Loom.correct_usage(i, c, correction)
  end

  test "retained event cursors expire without silently skipping subscription pages", %{
    context: c,
    policy: policy
  } do
    entry = %{module: Operation, options: %{owner: self()}, effect: :read_only}

    i =
      start_supervised!(
        {Loom,
         id: "history-sdk",
         storage: :ets,
         event_history_limit: 1,
         authorization: %{module: Policy, options: %{policy: policy}},
         operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}}
      )

    {:ok, %{workflow_id: id}} =
      Loom.submit(i, c, Loom.Workflow.submission(Loom.Testing.fixture(), "history", "host", %{}))

    {:ok, snapshot} = Loom.Testing.await_status(i, c, id, :waiting_for_approval)
    assert {:error, %{code: :cursor_expired, oldest_cursor: oldest}} = Loom.events(i, c, id)
    assert oldest == snapshot.event_history.oldest_cursor
    assert {:error, %{code: :cursor_expired}} = Loom.subscribe(i, c, id)
    {:ok, sub} = Loom.subscribe(i, c, id, after_sequence: oldest, interval: 10)
    assert_receive {:loom_events, ^sub, [_], cursor}
    monitor = Process.monitor(sub)

    {:ok, command} =
      Loom.Workflow.decision(snapshot, "accept", "approve-history", :approve, "receipt")

    {:ok, receipt} = Loom.decide_gate(i, c, command)
    {:ok, done} = Loom.Testing.await_status(i, c, id, :completed)
    assert :ok = Loom.Subscription.ack(sub, cursor)
    assert_receive {:loom_subscription_error, ^sub, %{code: :cursor_expired}}
    assert_receive {:DOWN, ^monitor, :process, ^sub, :normal}
    assert {:ok, ^receipt} = Loom.decide_gate(i, c, command)

    assert {:error, %{code: :cursor_ahead}} =
             Loom.events(i, c, id, after_sequence: done.revision + 1)

    {:ok, resumed} = Loom.subscribe(i, c, id, after_sequence: done.revision, interval: 10)
    refute_receive {:loom_events, ^resumed, _, _}, 30
    GenServer.stop(resumed)
  end

  defmodule Redactor do
    @behaviour Loom.Activity
    def redact(record, _),
      do: {:ok, %{record | text: String.replace(record.text, "secret", "[REDACTED]")}}
  end

  defmodule Inventory do
    @behaviour Loom.ExecutorInventory
    def snapshot(context, _) do
      now = System.system_time(:millisecond)

      {:ok,
       %{
         schema_version: 1,
         observed_at_unix_ms: now,
         executors: [
           %{
             executor_id: "sdk-executor",
             name: "SDK executor",
             scope: context.scope,
             health: :degraded,
             observed_at_unix_ms: now,
             active: 0,
             max_concurrency: 4
           }
         ]
       }}
    end
  end

  setup do
    table = :ets.new(:policy, [:set, :public])
    entry = %{module: Operation, options: %{owner: self()}, effect: :read_only}

    instance =
      start_supervised!(
        {Loom,
         [
           id: Loom.PostgresTestStorage.id(),
           name: __MODULE__.Instance,
           storage: Loom.PostgresTestStorage.storage(),
           authorization: %{module: Policy, options: %{policy: table}},
           activity: %{module: Redactor, options: %{}},
           executor_inventory: %{module: Inventory, options: %{}},
           operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}
         ]}
      )

    context = %{
      schema_version: 1,
      scope: %{application: "sdk", tenant: "t", resource: "doc"},
      actor: %{id: "user", authority_ref: "grant"}
    }

    %{instance: instance, context: context, policy: table}
  end

  test "builders produce the canonical fixture and an authorized gate completes", %{context: c} do
    fixture = Loom.Testing.fixture()

    definition =
      Loom.Workflow.new("draft-review",
        definition_version: "1",
        policy_version: "1",
        limits: fixture.limits
      )
      |> Loom.Workflow.operation("draft", "fixture.draft", "1",
        input: %{"mode" => "deterministic"}
      )
      |> Loom.Workflow.operation("review", "fixture.review", "1", dependencies: ["draft"])
      |> Loom.Workflow.gate("accept", "host-acceptance-v1", dependencies: ["review"])

    assert definition == fixture
    assert {:ok, ^definition} = Loom.Workflow.validate(definition)
    command = Loom.Workflow.submission(definition, "one", "host-one", %{})
    assert {:ok, %{workflow_id: id}} = Loom.submit(__MODULE__.Instance, c, command)
    assert {:ok, %{workflow_id: ^id}} = Loom.submit(__MODULE__.Instance, c, command)

    assert {:ok, snapshot} =
             Loom.Testing.await_status(__MODULE__.Instance, c, id, :waiting_for_approval)

    assert {:ok, decision} =
             Loom.Workflow.decision(snapshot, "accept", "approve", :approve, "receipt")

    assert {:ok, _} = Loom.decide_gate(__MODULE__.Instance, c, decision)
    assert {:ok, done} = Loom.Testing.await_status(__MODULE__.Instance, c, id, :completed)
    assert {:ok, %{workflows: [%{workflow_id: ^id}]}} = Loom.list(__MODULE__.Instance, c)

    assert {:error, %{code: :gate_not_waiting}} =
             Loom.Workflow.decision(done, "accept", "late", :approve, "receipt")

    assert {:error, %{code: :invalid_input}} = Loom.events(__MODULE__.Instance, c, id, limit: 0)
  end

  test "filtered approval history retains exact gate identity and reads passively", %{
    instance: i,
    context: c,
    policy: policy
  } do
    {:ok, %{workflow_id: id}} =
      Loom.submit(
        i,
        c,
        Loom.Workflow.submission(Loom.Testing.fixture(), "history", "history", %{})
      )

    {:ok, run} = Loom.Testing.await_status(i, c, id, :waiting_for_approval)
    gate_id = List.last(run.steps).gate_id
    {:ok, command} = Loom.Workflow.decision(run, "accept", "decide", :approve, "receipt")
    {:ok, _} = Loom.decide_gate(i, c, command)
    {:ok, done} = Loom.Testing.await_status(i, c, id, :completed)
    assert List.last(done.steps).gate_id == gate_id

    assert {:ok, %{events: [event], has_more: false}} =
             Loom.events(i, c, id, types: ["workflow_gate_decided"], limit: 1)

    assert event.data["gate_id"] == gate_id
    assert event.data["candidate_digest"] == command.candidate_digest

    assert {:ok, %{events: [^event]}} =
             Loom.events(i, c, id,
               types: ["workflow_gate_decided"],
               after_sequence: event.sequence - 1,
               limit: 1
             )

    assert {:ok, ^done} = Loom.get(i, c, id)
    assert {:error, %{code: :invalid_input}} = Loom.events(i, c, id, types: [])
    :ets.insert(policy, {:read, :deny})
    assert {:error, %{code: :forbidden}} = Loom.events(i, c, id, types: ["workflow_gate_decided"])
  end

  test "cancellation reaches the native worker", %{instance: i, context: c} do
    command =
      Loom.Workflow.submission(Loom.Testing.fixture(), "cancel", "host", %{"mode" => "delayed"})

    {:ok, %{workflow_id: id}} = Loom.submit(i, c, command)
    assert_receive {:worker, worker}
    # Status revision can still advance while startup notifications drain.
    {:ok, snapshot} = Loom.get(i, c, id)
    result = Loom.cancel(i, c, Loom.Workflow.cancellation(snapshot, "cancel-command", "stop"))

    if match?({:error, %{code: :stale_revision}}, result) do
      {:ok, newer} = Loom.get(i, c, id)

      assert {:ok, _} =
               Loom.cancel(i, c, Loom.Workflow.cancellation(newer, "cancel-command", "stop"))
    else
      assert {:ok, _} = result
    end

    assert {:ok, _} = Loom.Testing.await_status(i, c, id, :cancelled)
    refute Process.alive?(worker)
  end

  test "attempt evidence binds workflow, step and attempt and rechecks authority", %{
    instance: i,
    context: c,
    policy: policy
  } do
    {:ok, %{workflow_id: id}} =
      Loom.submit(
        i,
        c,
        Loom.Workflow.submission(Loom.Testing.fixture(), "evidence", "host", %{"source" => "test"})
      )

    {:ok, %{steps: [draft, review | _]}} =
      Loom.Testing.await_status(i, c, id, :waiting_for_approval)

    [attempt] = draft.attempts
    assert {:ok, evidence} = Loom.attempt(i, c, id, draft.id, attempt.attempt_id)
    assert evidence.input["workflow"] == %{"source" => "test"}
    assert evidence.output == %{"draft" => "draft-v1"}
    assert {:error, %{code: :not_found}} = Loom.attempt(i, c, id, review.id, attempt.attempt_id)
    :ets.insert(policy, {:read, :deny})
    assert {:error, %{code: :forbidden}} = Loom.attempt(i, c, id, draft.id, attempt.attempt_id)
  end

  test "subscriptions bound delivery, recheck authorization and reconnect from an acknowledged cursor",
       %{instance: i, context: c, policy: policy} do
    {:ok, %{workflow_id: id}} =
      Loom.submit(i, c, Loom.Workflow.submission(Loom.Testing.fixture(), "events", "host", %{}))

    {:ok, _} = Loom.Testing.await_status(i, c, id, :waiting_for_approval)
    {:ok, subscription} = Loom.subscribe(i, c, id, limit: 1, interval: 10)
    assert_receive {:loom_events, ^subscription, [first], 1}
    assert first.workflow_id == id
    refute_receive {:loom_events, ^subscription, _, _}, 40
    assert {:error, :invalid_ack} = Loom.Subscription.ack(subscription, 2)

    assert Task.async(fn -> Loom.Subscription.ack(subscription, 1) end) |> Task.await() ==
             {:error, :invalid_ack}

    :ets.insert(policy, {:read, :deny})
    assert :ok = Loom.Subscription.ack(subscription, 1)
    assert_receive {:loom_subscription_error, ^subscription, %{code: :forbidden}}
    :ets.delete(policy, :read)
    {:ok, resumed} = Loom.subscribe(i, c, id, after_sequence: 1, limit: 2, interval: 10)
    assert_receive {:loom_events, ^resumed, events, 3}
    assert Enum.map(events, & &1.sequence) == [2, 3]
    GenServer.stop(resumed)

    assert {:error, %{code: :invalid_subscription_options}} =
             Loom.subscribe(i, c, id, interval: 0)
  end

  test "subscriber death stops polling and a foreign scope is rejected", %{
    instance: i,
    context: c
  } do
    {:ok, %{workflow_id: id}} =
      Loom.submit(i, c, Loom.Workflow.submission(Loom.Testing.fixture(), "scope", "host", %{}))

    wrong = put_in(c.scope.tenant, "other")
    assert {:error, %{code: :not_found}} = Loom.get(i, wrong, id)
    assert {:error, %{code: :not_found}} = Loom.events(i, wrong, id)
    assert {:error, %{code: :not_found}} = Loom.subscribe(i, wrong, id)
    parent = self()

    client =
      spawn(fn ->
        {:ok, sub} = Loom.subscribe(i, c, id)
        send(parent, {:subscription, sub})
        receive do: (:quit -> :ok)
      end)

    assert_receive {:subscription, sub}
    monitor = Process.monitor(sub)
    send(client, :quit)
    assert_receive {:DOWN, ^monitor, :process, ^sub, :normal}
  end

  test "subscription reports instance shutdown without terminating its caller", %{
    instance: i,
    context: c
  } do
    {:ok, %{workflow_id: id}} =
      Loom.submit(i, c, Loom.Workflow.submission(Loom.Testing.fixture(), "shutdown", "host", %{}))

    {:ok, subscription} = Loom.subscribe(i, c, id, limit: 1)
    assert_receive {:loom_events, ^subscription, _, cursor}
    monitor = Process.monitor(subscription)
    stop_supervised!({Loom.Instance, :loom_instance.options(i).instance_id})
    assert :ok = Loom.Subscription.ack(subscription, cursor)
    assert_receive {:loom_subscription_error, ^subscription, %{code: :unavailable}}
    assert_receive {:DOWN, ^monitor, :process, ^subscription, :normal}
  end

  test "loading the SDK has no Mnesia dependency" do
    refute :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
    refute :mnesia in Application.spec(:loom_store, :applications)
    refute :mnesia in (Application.spec(:loom_store, :included_applications) || [])
  end

  test "activity subscriptions bound delivery, resume from cursors and recheck authorization", %{
    instance: i,
    context: c,
    policy: policy
  } do
    {:ok, %{workflow_id: id}} =
      Loom.submit(
        i,
        c,
        Loom.Workflow.submission(Loom.Testing.fixture(), "activity", "host", %{
          "mode" => "activity"
        })
      )

    assert_receive {:activity_worker, worker, attempt}, 1000
    {:ok, empty} = Loom.subscribe_activity(i, c, id, "draft", attempt, interval: 10)
    assert_receive {:loom_activity, ^empty, %{entries: [], next_cursor: 0, capture_enabled: true}}
    assert :ok = Loom.ActivitySubscription.ack(empty, 0)
    refute_receive {:loom_activity, ^empty, _}, 40
    GenServer.stop(empty)
    send(worker, {:emit, self(), "secret"})
    assert_receive {:emitted, {:ok, %{sequence: 1}}}

    {:ok, subscription} =
      Loom.subscribe_activity(i, c, id, "draft", attempt, limit: 1, interval: 10)

    assert_receive {:loom_activity, ^subscription, page}
    assert [%{sequence: 1, text: "[REDACTED]"}] = page.entries
    send(worker, {:emit, self(), "second"})
    assert_receive {:emitted, {:ok, %{sequence: 2}}}
    refute_receive {:loom_activity, ^subscription, _}, 40
    assert {:error, :invalid_ack} = Loom.ActivitySubscription.ack(subscription, 2)

    assert Task.async(fn -> Loom.ActivitySubscription.ack(subscription, 1) end) |> Task.await() ==
             {:error, :invalid_ack}

    GenServer.stop(subscription)

    {:ok, resumed} =
      Loom.subscribe_activity(i, c, id, "draft", attempt, after_sequence: 1, interval: 10)

    assert_receive {:loom_activity, ^resumed, %{entries: [%{sequence: 2}], next_cursor: 2}}
    :ets.insert(policy, {:read, :deny})
    assert :ok = Loom.ActivitySubscription.ack(resumed, 2)
    assert_receive {:loom_subscription_error, ^resumed, %{code: :forbidden}}
    :ets.delete(policy, :read)
    assert {:error, %{code: :not_found}} = Loom.activity(i, c, id, "review", attempt)

    assert {:error, %{code: :invalid_subscription_options}} =
             Loom.subscribe_activity(i, c, id, "draft", attempt, interval: 0)

    parent = self()

    client =
      spawn(fn ->
        {:ok, sub} = Loom.subscribe_activity(i, c, id, "draft", attempt, after_sequence: 2)
        send(parent, {:activity_sub, sub})
        receive do: (:quit -> :ok)
      end)

    assert_receive {:activity_sub, sub}
    monitor = Process.monitor(sub)
    send(client, :quit)
    assert_receive {:DOWN, ^monitor, :process, ^sub, :normal}
    send(worker, :finish)
  end

  test "aggregate exposes a creation cohort and shares list totals", %{
    instance: i,
    context: c,
    policy: policy
  } do
    command = Loom.Workflow.submission(Loom.Testing.fixture(), "cohort", "cohort-run", %{})
    {:ok, %{workflow_id: id}} = Loom.submit(i, c, command)
    {:ok, snapshot} = Loom.Testing.await_status(i, c, id, :waiting_for_approval)

    range = [
      created_from_unix_ms: snapshot.created_at_unix_ms,
      created_before_unix_ms: snapshot.created_at_unix_ms + 1
    ]

    assert {:ok, %{total: 1, by_status: %{waiting_for_approval: 1}}} = Loom.aggregate(i, c, range)

    assert {:ok, %{workflows: [], aggregate: %{total: 1}}} =
             Loom.list(i, c, range ++ [after_id: "zz"])

    assert {:ok, page} = Loom.list(i, c, range ++ [order: :created_desc, scan_limit: 1])
    assert is_binary(page.next_cursor) && byte_size(page.next_cursor) > 0

    assert {:ok, %{workflows: [], aggregate: %{total: 1}}} =
             Loom.list(i, c, range ++ [order: :created_desc, cursor: page.next_cursor])

    assert {:error, %{code: :invalid_cursor}} =
             Loom.list(
               i,
               c,
               range ++ [order: :created_desc, cursor: page.next_cursor, search: "changed"]
             )

    assert {:ok, %{execution: execution}} =
             Loom.aggregate(i, c, range ++ [include_execution: true])

    assert {:ok, %{usage: %{unaccounted_count: 2, total_usage_microunits: :null}}} =
             Loom.aggregate(i, c, range ++ [include_usage: true])

    assert {:ok, %{usage: %{status: :query_limit_exceeded}}} =
             Loom.aggregate(i, c, range ++ [include_usage: true, attempt_scan_limit: 1])

    assert {:error, _} = Loom.aggregate(i, c, range ++ [include_usage: "true"])

    assert execution.waiting_gates == 1
    assert Enum.map(execution.operations, & &1.operation) == ["fixture.draft", "fixture.review"]
    assert Enum.all?(execution.operations, &(&1.by_status.completed == 1))
    assert execution.remote_health == :unknown
    assert execution.outstanding_reservations.status == :available
    assert execution.outstanding_reservations.held == 0
    assert execution.outstanding_reservations.released == 2
    assert execution.outstanding_reservations.limit_kind == :unlimited

    assert {:ok, %{execution: %{outstanding_reservations: %{status: :query_limit_exceeded}}}} =
             Loom.aggregate(i, c, range ++ [include_execution: true, attempt_scan_limit: 1])

    :ets.insert(policy, {:observe_capacity, :deny})

    assert {:ok,
            %{aggregate: %{execution: %{local: %{max_workers: :null, limit_visible: false}}}}} =
             Loom.list(i, c, range ++ [include_execution: true, after_id: "zz"])

    assert {:error, _} = Loom.aggregate(i, c, [])
    :ets.insert(policy, {:list, :deny})
    assert {:error, %{code: :forbidden}} = Loom.aggregate(i, c, range)
  end

  test "history measures finish time independently of creation", %{
    instance: i,
    context: c,
    policy: policy
  } do
    {:ok, %{workflow_id: id}} =
      Loom.submit(
        i,
        c,
        Loom.Workflow.submission(Loom.Testing.fixture(), "history", "history-run", %{})
      )

    {:ok, snapshot} = Loom.Testing.await_status(i, c, id, :waiting_for_approval)
    # Use a real lifecycle transition; no synthetic timestamp edits in the SDK test.
    Process.sleep(2)
    {:ok, _} = Loom.cancel(i, c, Loom.Workflow.cancellation(snapshot, "finish", "done"))
    {:ok, finished} = Loom.Testing.await_status(i, c, id, :cancelled)

    range = [
      from_unix_ms: finished.finished_at_unix_ms,
      before_unix_ms: finished.finished_at_unix_ms + 1,
      bucket_ms: 1
    ]

    assert snapshot.created_at_unix_ms < finished.finished_at_unix_ms

    assert {:ok,
            %{
              summary: %{total: 1, by_status: %{cancelled: 1}, duration: %{known_count: 1}},
              complete: true
            }} = Loom.history(i, c, range)

    assert {:ok, %{total: 0}} =
             Loom.aggregate(i, c,
               created_from_unix_ms: finished.finished_at_unix_ms,
               created_before_unix_ms: finished.finished_at_unix_ms + 1
             )

    assert {:error, %{code: :invalid_input}} = Loom.history(i, c, [])
    :ets.insert(policy, {:list, :deny})
    assert {:error, %{code: :forbidden}} = Loom.history(i, c, range)
  end

  test "executor inventory has separate authority and reported capacity", %{
    instance: i,
    context: c,
    policy: policy
  } do
    assert {:ok, %{status: :available, executors: [row]}} = Loom.executors(i, c)
    assert row.health == :degraded
    assert row.active == 0
    assert row.max_concurrency == 4
    :ets.insert(policy, {:observe_executor, :deny})
    assert {:ok, %{status: :available, executors: []}} = Loom.executors(i, c)
    :ets.insert(policy, {:observe_executors, :deny})
    assert {:error, %{code: :forbidden}} = Loom.executors(i, c)
    assert {:error, %{code: :unavailable}} = Loom.executors(__MODULE__.Missing, c)
  end

  test "dead instances yield a structured lifecycle error", %{context: c} do
    assert {:error, %{code: :unavailable}} = Loom.get(__MODULE__.Missing, c, "missing")
  end

  test "OTP via names and normal supervisor restarts retain a stable reference", %{
    context: c,
    policy: policy
  } do
    start_supervised!({Registry, keys: :unique, name: __MODULE__.Registry})
    name = {:via, Registry, {__MODULE__.Registry, "registered"}}

    first =
      start_supervised!(
        {Loom,
         [
           id: "via-instance",
           name: name,
           storage: :ets,
           authorization: %{module: Policy, options: %{policy: policy}}
         ]}
      )

    assert GenServer.whereis(name) == first
    assert {:ok, %{workflows: []}} = Loom.list(name, c)
    Process.exit(first, :kill)

    replacement =
      Enum.reduce_while(1..100, nil, fn _, _ ->
        case GenServer.whereis(name) do
          pid when is_pid(pid) and pid != first ->
            {:halt, pid}

          _ ->
            Process.sleep(5)
            {:cont, nil}
        end
      end)

    assert is_pid(replacement)
    assert {:ok, %{workflows: []}} = Loom.list(name, c)
  end
end
