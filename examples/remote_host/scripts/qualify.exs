# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Invoked by scripts/check_remote_host.py, always in disposable directories.
[mode, key_path, endpoint_path, evidence_path] = System.argv()
{:ok, _} = Application.ensure_all_started(:remote_host)
Code.require_file("database.exs", __DIR__)

database =
  if mode in ["receiver", "receiver-drop"],
    do: "loom_pg4_remote_receiver",
    else: "loom_pg4_remote_sender"

{:ok, pool} =
  RemoteHost.start_storage(:remote_qualification, RemoteHost.TestDatabase.config(database))

false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
secret = File.read!(key_path)

await = fn await, fun, n ->
  if n == 0, do: raise("remote qualification timed out")

  case fun.() do
    nil ->
      Process.sleep(20)
      await.(await, fun, n - 1)

    value ->
      value
  end
end

if mode in ["receiver-drop", "receiver"] do
  counter = :atomics.new(1, [])

  filter = fn action, _ ->
    not (mode == "receiver-drop" and action == :deliver and :atomics.add_get(counter, 1, 1) == 1)
  end

  {:ok, _} = RemoteHost.start_receiver(secret, pool: pool, reply_filter: filter)
  endpoint = RemoteHost.Receiver.endpoint()

  File.write!(
    endpoint_path <> ".tmp",
    :json.encode(%{"port" => endpoint.port, "receiver_id" => endpoint.receiver_id})
  )

  File.rename!(endpoint_path <> ".tmp", endpoint_path)

  Process.sleep(:infinity)
else
  endpoint = endpoint_path |> File.read!() |> :json.decode()

  config = %{
    pool: pool,
    port: endpoint["port"],
    receiver_id: endpoint["receiver_id"],
    secret: secret,
    auto_dispatch: mode == "recover"
  }

  {:ok, _} = RemoteHost.start_sender(config)
  context = RemoteHost.context()

  # Every sender boot observes the pinned receiver, including its restarted VM.
  {:ok, %{status: :available, executors: [executor]}} = Loom.executors(RemoteHost.Loom, context)
  true = executor.executor_id == config.receiver_id
  :healthy = executor.health
  :fresh = executor.freshness
  :null = executor.active

  rows = if mode == "queue", do: [], else: evidence_path |> File.read!() |> :json.decode()

  envelopes =
    if mode == "queue",
      do: %{},
      else:
        evidence_path
        |> Kernel.<>(".envelopes")
        |> File.read!()
        |> :erlang.binary_to_term([:safe])

  case mode do
    "queue" ->
      rows =
        for id <- ["lost-reply", "cancel-queued"] do
          {:ok, %{workflow_id: workflow}} = RemoteHost.submit(id)

          {:ok, snapshot} =
            Loom.Testing.await_status(RemoteHost.Loom, context, workflow, :suspended)

          [attempt] = hd(snapshot.steps).attempts
          :unconfirmed = attempt.submission.status
          :held = attempt.capacity.status
          :reserved = attempt.budget.status
          %{"workflow" => workflow, "attempt" => attempt.attempt_id}
        end

      File.write!(evidence_path, :json.encode(rows))
      {:ok, pending} = RemoteHost.Sender.entries()
      envelopes = Map.new(pending, &{&1.envelope.workflow_id, &1.envelope})
      File.write!(evidence_path <> ".envelopes", :erlang.term_to_binary(envelopes))

    "deliver" ->
      [lost, _] = rows
      {:ok, pending} = RemoteHost.Sender.entries()
      row = Enum.find(pending, &(&1.envelope.workflow_id == lost["workflow"]))

      {:ok, %{state: :uncertain, attempts: 1, result: :undefined, last_error: :delivery_failed}} =
        RemoteHost.Sender.dispatch(row.envelope)

      {:ok, evidence} =
        Loom.attempt(RemoteHost.Loom, context, lost["workflow"], "write", lost["attempt"])

      :uncertain = evidence.status
      :held = evidence.capacity.status
      :reserved = evidence.budget.status

    "cancel" ->
      [_, cancelled] = rows
      {:ok, snapshot} = Loom.get(RemoteHost.Loom, context, cancelled["workflow"])

      command =
        Loom.Workflow.effect_cancellation(
          snapshot,
          "write",
          cancelled["attempt"],
          "durable-fence"
        )

      {:ok, _} = Loom.cancel_effect(RemoteHost.Loom, context, command)

      await.(
        await,
        fn ->
          case Loom.attempt(
                 RemoteHost.Loom,
                 context,
                 cancelled["workflow"],
                 "write",
                 cancelled["attempt"]
               ) do
            {:ok,
             %{status: :cancelled, capacity: %{status: :released}, budget: %{status: :settled}}} ->
              :ok

            _ ->
              nil
          end
        end,
        250
      )

    "recover" ->
      [lost, _] = rows
      # The actual supervised dispatcher redelivers the exact original envelope.
      await.(
        await,
        fn ->
          case RemoteHost.Sender.local(envelopes[lost["workflow"]]) do
            {:ok, %{state: :settled, attempts: 2, result: %{output: %{"writes" => 1}}}} -> :ok
            _ -> nil
          end
        end,
        250
      )

      {:ok, snapshot} = Loom.get(RemoteHost.Loom, context, lost["workflow"])
      :suspended = snapshot.status
      :uncertain = hd(hd(snapshot.steps).attempts).status

      command =
        Loom.Workflow.reconciliation(snapshot, "write", lost["attempt"], "recover-authenticated")

      {:ok, receipt} = Loom.reconcile(RemoteHost.Loom, context, command)

      await.(
        await,
        fn ->
          case Loom.attempt(RemoteHost.Loom, context, lost["workflow"], "write", lost["attempt"]) do
            {:ok,
             %{
               status: :completed,
               output: %{"writes" => 1},
               submission: %{status: :recovered},
               capacity: %{status: :released},
               budget: %{status: :settled, usage_microunits: 0}
             }} ->
              :ok

            _ ->
              nil
          end
        end,
        250
      )

      {:ok, ^receipt} = Loom.reconcile(RemoteHost.Loom, context, command)
      {:ok, paused} = Loom.get(RemoteHost.Loom, context, lost["workflow"])
      :suspended = paused.status
      1 = hd(paused.steps).attempt_count

    "verify" ->
      [lost, cancelled] = rows

      {:ok, %{state: :settled, attempts: 2}} =
        RemoteHost.Sender.local(envelopes[lost["workflow"]])

      {:ok, %{state: :settled, attempts: 0, fence_attempts: 1}} =
        RemoteHost.Sender.local(envelopes[cancelled["workflow"]])

      for row <- rows do
        {:ok, evidence} =
          Loom.attempt(RemoteHost.Loom, context, row["workflow"], "write", row["attempt"])

        :released = evidence.capacity.status
        :settled = evidence.budget.status
        0 = evidence.budget.usage_microunits
      end

      {:ok, %{status: :cancelled}} =
        Loom.attempt(
          RemoteHost.Loom,
          context,
          cancelled["workflow"],
          "write",
          cancelled["attempt"]
        )

      {:ok, paused} = Loom.get(RemoteHost.Loom, context, lost["workflow"])

      {:ok, _} =
        Loom.resume(
          RemoteHost.Loom,
          context,
          Loom.Workflow.resumption(paused, "finish-reconciled")
        )

      {:ok, done} =
        Loom.Testing.await_status(RemoteHost.Loom, context, lost["workflow"], :completed)

      1 = hd(done.steps).attempt_count
      %{"writes" => 1} = hd(done.steps).output
  end

  IO.puts("Remote host #{mode} passed")
  :erlang.halt(0, flush: false)
end
