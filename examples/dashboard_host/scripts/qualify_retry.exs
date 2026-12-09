# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Invoked by scripts/check_host_retry.py with an exclusively owned temporary DB.
[mode, path] = System.argv()
Application.put_env(:dashboard_host, :seed, false)
Application.put_env(:dashboard_host, :capacity, %{max_outstanding: 1})
Application.put_env(:dashboard_host, :budget_microunits, 30)
{:ok, _} = Application.ensure_all_started(:dashboard_host)

if Application.fetch_env!(:dashboard_host, :storage) == :postgres,
  do: false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))

context = DashboardHost.Demo.context()

await = fn await, fun, left ->
  if left == 0, do: raise("retry qualification timed out")

  case fun.() do
    {:ok, value} ->
      value

    _ ->
      Process.sleep(10)
      await.(await, fun, left - 1)
  end
end

if mode == "inspect" do
  {:ok, %{workflow_id: id}} = DashboardHost.Demo.submit("Durable retry", "retryable")
  {:ok, snapshot} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :suspended)
  attempt = hd(hd(snapshot.steps).attempts)

  command =
    Loom.Workflow.reconciliation(snapshot, "draft", attempt.attempt_id, "verify-retry-fence")

  {:ok, _} = Loom.reconcile(DashboardHost.Loom, context, command)

  verified =
    await.(
      await,
      fn ->
        {:ok, run} = Loom.get(DashboardHost.Loom, context, id)
        if run.continuation.retry.eligible, do: {:ok, run}, else: false
      end,
      500
    )

  7 = hd(hd(verified.steps).attempts).budget.usage_microunits
  %{store: store} = :loom_instance.dependencies(DashboardHost.Loom)
  {:ok, execution} = :loom_store.get(store, :executions, attempt.attempt_id)
  original = elem(execution, tuple_size(execution) - 1).intent
  File.write!(path, :erlang.term_to_binary(%{id: id, snapshot: verified, original: original}))
  :erlang.halt(0, flush: false)
else
  # This is the trusted artifact created by the previous fixture VM.
  saved = path |> File.read!() |> :erlang.binary_to_term()
  id = saved.id
  {:ok, snapshot} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :suspended)
  :suspended = snapshot.status
  true = snapshot.continuation.deadline_unix_ms == saved.snapshot.continuation.deadline_unix_ms
  :cancelled = DashboardHost.EffectReceipts.commit(saved.original, %{"late" => true}).outcome
  nil = DashboardHost.EffectReceipts.document(saved.original)

  if mode == "retry" do
    true = snapshot.continuation.retry.eligible

    command =
      Loom.Workflow.retry(snapshot, "draft", saved.original.attempt_id, "retry-after-restart")

    {:ok, receipt} = Loom.retry(DashboardHost.Loom, context, command)

    {:ok, resumed} =
      Loom.Testing.await_status(DashboardHost.Loom, context, id, :waiting_for_approval)

    [old, new] = hd(resumed.steps).attempts
    :superseded = old.status
    :released = old.capacity.status
    7 = old.budget.usage_microunits
    7 = new.budget.usage_microunits
    2 = new.number
    true = new.retry.previous_attempt_id == old.attempt_id
    {:ok, evidence} = Loom.attempt(DashboardHost.Loom, context, id, "draft", new.attempt_id)
    "Retried draft" = evidence.output["draft"]
    {:ok, ^receipt} = Loom.retry(DashboardHost.Loom, context, command)

    File.write!(
      path,
      :erlang.term_to_binary(
        Map.merge(saved, %{command: command, receipt: receipt, after_retry: resumed})
      )
    )

    :erlang.halt(0, flush: false)
  else
    "verify" = mode
    :interrupted = snapshot.continuation.status
    1 = snapshot.continuation.count
    true = Enum.take(snapshot.steps, 2) == Enum.take(saved.after_retry.steps, 2)
    true = snapshot.continuation.eligible
    false = snapshot.continuation.retry.eligible
    {:ok, receipt} = Loom.retry(DashboardHost.Loom, context, saved.command)
    true = receipt == saved.receipt
    {:ok, paused} = Loom.get(DashboardHost.Loom, context, id)
    :suspended = paused.status

    {:ok, _} =
      Loom.resume(
        DashboardHost.Loom,
        context,
        Loom.Workflow.resumption(paused, "continue-after-retry")
      )

    {:ok, final} =
      Loom.Testing.await_status(DashboardHost.Loom, context, id, :waiting_for_approval)

    true = Enum.take(final.steps, 2) == Enum.take(saved.after_retry.steps, 2)
    2 = final.continuation.count
    :cancelled = DashboardHost.EffectReceipts.commit(saved.original, %{"late" => true}).outcome

    IO.puts(
      "Retry receipts, separate charges, original fence and explicit recovery survived two abrupt VM exits"
    )
  end
end
