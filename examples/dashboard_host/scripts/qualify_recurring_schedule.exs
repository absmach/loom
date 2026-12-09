# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Called only with scripts/check_host_recurring_schedule.py's disposable store.
defmodule RecurringQualification.Policy do
  def authorize(:submit, _, _, %{table: table}) do
    case :ets.lookup(table, :submission) do
      [{_, {:pause, owner}}] ->
        send(owner, {:before_submit, self()})
        receive do: (:continue -> :allow)

      [{_, {:hold_ack, _store, _key, owner}}] ->
        # SQL trigger blocks only the occurrence acknowledgement after submission.
        send(owner, {:ack_lock, self()})
        :allow

      [{_, :deny}] ->
        :deny

      _ ->
        :allow
    end
  end

  def authorize(_, _, _, _), do: :allow
end

defmodule RecurringQualification.Operation do
  def execute(envelope, _),
    do: Loom.Operation.result(envelope, :completed, %{"fixture" => "done"})
end

defmodule RecurringQualification do
  def await(fun, remaining \\ 600)
  def await(_, 0), do: raise("recurring qualification timed out")

  def await(fun, remaining) do
    case fun.() do
      {:ok, value} ->
        value

      _ ->
        Process.sleep(10)
        await(fun, remaining - 1)
    end
  end
end

[mode, path] = System.argv()
backup = path <> ".backup"
{:ok, _} = Application.ensure_all_started(:loom_elixir)

"1" = System.fetch_env!("LOOM_PG_DASHBOARD_TEST")
"loom_pg4_dashboard_recurring" = System.fetch_env!("LOOM_PG_DATABASE")
config = Application.fetch_env!(:dashboard_host, :postgres)

{:ok, pool} =
  Loom.Postgres.start_pool(
    :recurring_pool,
    Map.put(config, :password, System.fetch_env!("LOOM_PG_PASSWORD"))
  )

table = :ets.new(:recurring_policy, [:public, :set])
if mode in ["backup", "restore"], do: :ets.insert(table, {:submission, :deny})
entry = %{module: RecurringQualification.Operation, options: %{}, effect: :read_only}

{:ok, instance} =
  Loom.start_link(
    id: "recurring-qualification",
    storage: {:postgres, pool},
    # Runs active at an abrupt exit are suspended for the operator flow this
    # qualifies; the automatic default is covered by the SDK's crash suite.
    restart_recovery: :explicit,
    authorization: %{module: RecurringQualification.Policy, options: %{table: table}},
    operations: %{{"fixture.draft", "1"} => entry}
  )

context = %{
  schema_version: 1,
  scope: %{application: "recurring", tenant: "fixture", resource: "workspace"},
  actor: %{id: "owner", authority_ref: "current-grant"}
}

%{store: store} = :loom_instance.dependencies(instance)
key = {context.scope, "hourly"}

history = fn ->
  {:ok, result} = Loom.schedule_history(instance, context, "hourly")
  result.occurrences
end

save = fn value -> File.write!(path, :erlang.term_to_binary(value)) end
saved = if mode != "intent", do: path |> File.read!() |> :erlang.binary_to_term()

case mode do
  "intent" ->
    :ets.insert(table, {:submission, {:pause, self()}})
    definition = %{Loom.Testing.fixture() | steps: [hd(Loom.Testing.fixture().steps)]}

    command =
      Loom.Schedule.create(definition, "hourly", "create", %{},
        interval_ms: 3_600_000,
        start_at_unix_ms: System.system_time(:millisecond) - 7_200_000,
        misfire: :coalesce,
        misfire_grace_ms: 1000,
        enabled: true,
        reason: "Reviewed recurring crash fixture"
      )

    {:ok, receipt} = Loom.create_schedule(instance, context, command)

    receive do
      {:before_submit, _} -> :ok
    after
      5000 -> raise "occurrence not submitted"
    end

    [pending] = history.()
    :pending = pending.status
    2 = pending.missed_count
    [] = :loom_store.list(store, :projects)
    {:ok, snapshot} = Loom.schedule(instance, context, "hourly")
    save.(%{command: command, receipt: receipt, pending: pending, snapshot: snapshot})
    IO.puts("PASS: durable automatic intent and coalesced cursor before submission")
    :erlang.halt(0, flush: false)

  "ack" ->
    first =
      RecurringQualification.await(fn ->
        case history.() do
          [%{status: :accepted} = item] -> {:ok, item}
          _ -> false
        end
      end)

    true = first.occurrence_id == saved.pending.occurrence_id
    true = first.scheduled_for_unix_ms == saved.pending.scheduled_for_unix_ms
    {:ok, _} = Loom.Testing.await_status(instance, context, first.workflow_id, :completed)
    {:ok, snapshot} = Loom.schedule(instance, context, "hourly")
    true = snapshot.next_due_unix_ms == saved.snapshot.next_due_unix_ms
    pause = Loom.Schedule.change(snapshot, "pause", false, "Pause after recovered occurrence")
    {:ok, pause_receipt} = Loom.set_schedule(instance, context, pause)
    {:ok, paused} = Loom.schedule(instance, context, "hourly")
    trigger = Loom.Schedule.trigger(paused, "manual", "Review second occurrence")
    first_executions = :loom_store.list(store, :executions)
    :ets.insert(table, {:submission, {:hold_ack, store, key, self()}})
    spawn(fn -> Loom.trigger_schedule(instance, context, trigger) end)

    receive do
      {:ack_lock, _} -> :ok
    after
      5000 -> raise "ack lock not acquired"
    end

    {:ok, record} = :loom_store.get(store, :schedule_occurrences, {key, 2})
    :pending = elem(record, 2).status

    workflow_id =
      :loom_workflow.id(
        "recurring-qualification",
        context.scope,
        elem(record, 2).submission.command_id
      )

    # Coherent reads observe the committed workflow while SQL acknowledgement is blocked.
    RecurringQualification.await(fn -> :loom_store.get(store, :projects, workflow_id) end)
    {:ok, trigger_receipt} = Loom.schedule_result(instance, context, "manual")

    save.(
      Map.merge(saved, %{
        first: first,
        pause: pause,
        pause_receipt: pause_receipt,
        trigger: trigger,
        trigger_receipt: trigger_receipt,
        second_workflow: workflow_id,
        first_executions: first_executions
      })
    )

    IO.puts("PASS: workflow durably created while occurrence acknowledgement is blocked")
    :erlang.halt(0, flush: false)

  "backup" ->
    entries =
      RecurringQualification.await(fn ->
        rows = history.()

        if length(rows) == 2 and Enum.all?(rows, &(&1.status == :accepted)),
          do: {:ok, rows},
          else: false
      end)

    original_executions =
      Enum.filter(:loom_store.list(store, :executions), &(elem(&1, 2) == saved.first.workflow_id))

    true = Enum.sort(original_executions) == Enum.sort(saved.first_executions)
    {:ok, _} = Loom.Testing.await_status(instance, context, saved.second_workflow, :suspended)
    {:ok, original} = Loom.create_schedule(instance, context, saved.command)
    true = original == saved.receipt
    {:ok, replay} = Loom.trigger_schedule(instance, context, saved.trigger)
    true = replay == saved.trigger_receipt
    {:ok, paused} = Loom.schedule(instance, context, "hourly")
    false = paused.enabled

    {_, 0} =
      System.cmd("python3", ["../../scripts/postgres_native_snapshot.py", "backup", backup])

    save.(
      Map.merge(saved, %{
        history: entries,
        paused: paused,
        executions: :loom_store.list(store, :executions)
      })
    )

    :ets.delete(table, :submission)

    {:ok, _} =
      Loom.trigger_schedule(
        instance,
        context,
        Loom.Schedule.trigger(paused, "after-backup", "After recovery point")
      )

    IO.puts(
      "PASS: original workflow observed with revoked submission authority; full backup retained"
    )

    :erlang.halt(0, flush: false)

  "restore" ->
    true = history.() == saved.history
    {:ok, paused} = Loom.schedule(instance, context, "hourly")
    true = paused == saved.paused
    {:error, %{code: :not_found}} = Loom.schedule_result(instance, context, "after-backup")
    {:ok, receipt} = Loom.trigger_schedule(instance, context, saved.trigger)
    true = receipt == saved.trigger_receipt
    {:ok, receipt} = Loom.set_schedule(instance, context, saved.pause)
    true = receipt == saved.pause_receipt
    true = length(:loom_store.list(store, :projects)) == 2
    true = Enum.sort(:loom_store.list(store, :executions)) == Enum.sort(saved.executions)

    IO.puts(
      "PASS: restore retained paused schedule, exact occurrences and receipts at its recovery point"
    )
end
