# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule RemoteHostTest do
  use ExUnit.Case, async: false
  alias RemoteHost.{Receiver, Sender, Wire}

  setup do
    RemoteHost.TestDatabase.reset_tests()

    {:ok, sender_pool} =
      RemoteHost.start_storage(
        :remote_sender_test,
        RemoteHost.TestDatabase.config("loom_pg4_remote_sender_test")
      )

    {:ok, receiver_pool} =
      RemoteHost.start_storage(
        :remote_receiver_test,
        RemoteHost.TestDatabase.config("loom_pg4_remote_receiver_test")
      )

    secret = :crypto.strong_rand_bytes(32)
    {:ok, receiver} = RemoteHost.start_receiver(secret, pool: receiver_pool)
    Process.unlink(receiver)

    config =
      Map.merge(Receiver.endpoint(), %{secret: secret, auto_dispatch: false, pool: sender_pool})

    {:ok, sender} = RemoteHost.start_sender(config)
    Process.unlink(sender)

    on_exit(fn ->
      if Process.alive?(sender), do: Supervisor.stop(sender)
      if Process.alive?(receiver), do: Supervisor.stop(receiver)
      Loom.Postgres.stop_pool(sender_pool)
      Loom.Postgres.stop_pool(receiver_pool)

      for {key, _} <- Application.get_all_env(:remote_host),
          do: Application.delete_env(:remote_host, key)
    end)

    %{
      config: config,
      sender: sender,
      receiver: receiver,
      sender_pool: sender_pool,
      receiver_pool: receiver_pool
    }
  end

  test "authenticated inventory is read-only and obeys receiver pins and current permissions", %{
    config: config
  } do
    {_, envelope} = queued("health-only")
    {:ok, view} = Loom.executors(RemoteHost.Loom, RemoteHost.context())
    assert view.status == :available

    assert [
             %{
               executor_id: id,
               health: :healthy,
               freshness: :fresh,
               active: :null,
               max_concurrency: :null
             }
           ] = view.executors

    assert id == config.receiver_id
    refute :erlang.term_to_binary(view) =~ config.secret
    refute inspect(view) =~ "remote_ref"
    assert {:ok, %{state: :pending, attempts: 0}} = Sender.local(envelope)
    assert %{outcome: :uncertain} = Sender.inspect_remote(envelope)

    wrong_key = %{config | secret: :crypto.strong_rand_bytes(32)}
    wrong_pin = %{config | receiver_id: "different-ledger"}

    assert {:error, :unavailable} =
             RemoteHost.ExecutorInventory.observe(RemoteHost.context(), wrong_key)

    assert {:error, :unavailable} =
             RemoteHost.ExecutorInventory.observe(RemoteHost.context(), wrong_pin)

    assert {:error, :forbidden} =
             Wire.request(config, :health, %{
               instance_id: "other",
               scope: RemoteHost.context().scope
             })

    RemoteHost.set_permission(:receiver, :health, false)

    assert {:ok, %{status: :unavailable, executors: []}} =
             Loom.executors(RemoteHost.Loom, RemoteHost.context())

    RemoteHost.set_permission(:receiver, :health, true)
    RemoteHost.set_permission(:sender, :health, false)
    assert {:ok, %{status: :unavailable}} = Loom.executors(RemoteHost.Loom, RemoteHost.context())
    RemoteHost.set_permission(:sender, :health, true)
    RemoteHost.set_permission(:native, :observe_executor, false)

    assert {:ok, %{status: :available, executors: []}} =
             Loom.executors(RemoteHost.Loom, RemoteHost.context())

    RemoteHost.set_permission(:native, :observe_executors, false)
    assert {:error, %{code: :forbidden}} = Loom.executors(RemoteHost.Loom, RemoteHost.context())
    assert {:ok, %{state: :pending, attempts: 0}} = Sender.local(envelope)
  end

  test "receiver loss removes current health instead of retaining a healthy report", %{
    receiver: receiver
  } do
    assert {:ok, %{executors: [%{health: :healthy}]}} =
             Loom.executors(RemoteHost.Loom, RemoteHost.context())

    Supervisor.stop(receiver)

    assert {:ok, %{status: :unavailable, executors: []}} =
             Loom.executors(RemoteHost.Loom, RemoteHost.context())
  end

  test "queue admission and native inspection do not execute remote work" do
    {snapshot, envelope} = queued("inspect-only")
    assert hd(hd(snapshot.steps).attempts).submission.status == :unconfirmed
    checked = check(snapshot, :reconcile, "missing")
    assert checked.status == :uncertain
    assert checked.capacity.status == :held
    assert checked.budget.status == :reserved
    assert {:ok, %{state: :pending, attempts: 0}} = Sender.local(envelope)
  end

  test "verified receiver completion settles capacity and budget through SDK without resume" do
    {snapshot, envelope} = queued("complete")
    assert [{:ok, %{state: :settled}}] = Sender.drain()
    evidence = check(snapshot, :reconcile, "observe")
    assert evidence.status == :completed
    assert evidence.output["writes"] == 1
    assert evidence.capacity.status == :released
    assert evidence.budget.status == :settled
    assert evidence.budget.usage_microunits == 0
    assert evidence.submission.status == :recovered
    {:ok, paused} = Loom.get(RemoteHost.Loom, RemoteHost.context(), snapshot.workflow_id)
    assert paused.status == :suspended
    assert hd(paused.steps).attempt_count == 1

    {:ok, _} =
      Loom.resume(
        RemoteHost.Loom,
        RemoteHost.context(),
        Loom.Workflow.resumption(paused, "resume")
      )

    assert {:ok, _} =
             Loom.Testing.await_status(
               RemoteHost.Loom,
               RemoteHost.context(),
               snapshot.workflow_id,
               :completed
             )

    assert %{output: %{"writes" => 1}} = Sender.inspect_remote(envelope)

    assert %{outcome: :uncertain} =
             RemoteHost.Operation.inspect(envelope, %{loom_remote_ref: "wrong"})
  end

  test "native cancellation fences queued delivery despite revoked delivery authority", %{
    config: config
  } do
    {snapshot, envelope} = queued("cancel")
    RemoteHost.set_permission(:sender, :deliver, false)
    evidence = check(snapshot, :cancel_effect, "fence")
    assert evidence.status == :cancelled
    assert evidence.capacity.status == :released
    assert evidence.budget.status == :settled
    assert {:ok, %{intent: :fence, attempts: 0, fence_attempts: 1}} = Sender.local(envelope)
    assert {:ok, %{outcome: :cancelled}} = Wire.request(config, :deliver, envelope)
  end

  test "cancellation reports completion when receiver mutation already won" do
    {snapshot, _} = queued("completion-won")
    [{:ok, %{state: :settled}}] = Sender.drain()

    assert %{status: :completed, output: %{"writes" => 1}} =
             check(snapshot, :cancel_effect, "late-stop")
  end

  test "receiver and current native authority are enforced separately" do
    {snapshot, envelope} = queued("revoked")
    RemoteHost.set_permission(:receiver, :deliver, false)
    assert [{:ok, %{state: :uncertain, last_error: :delivery_failed}}] = Sender.drain()
    assert %{outcome: :uncertain} = Sender.inspect_remote(envelope)
    RemoteHost.set_permission(:receiver, :deliver, true)
    Process.sleep(110)
    assert [{:ok, %{state: :settled}}] = Sender.drain()
    RemoteHost.set_permission(:native, :reconcile_complete, false)
    denied = check(snapshot, :reconcile, "denied-result")
    assert denied.status == :uncertain
    assert denied.reconciliation.error == :forbidden
    RemoteHost.set_permission(:native, :reconcile_complete, true)
    {:ok, latest} = Loom.get(RemoteHost.Loom, RemoteHost.context(), snapshot.workflow_id)
    assert %{status: :completed} = check(latest, :reconcile, "authorized-result")
    real = Sender.inspect_remote(envelope)

    assert RemoteHost.Policy.authorize(
             :reconcile_complete,
             RemoteHost.context(),
             Map.put(envelope, :result, %{real | receipt_ref: "forged"}),
             %{}
           ) == :deny

    forged_scope = put_in(RemoteHost.context(), [:scope, :tenant], "other")
    assert {:error, _} = Loom.get(RemoteHost.Loom, forged_scope, snapshot.workflow_id)
  end

  test "wrong keys, receiver identities and malformed frames cannot execute", %{config: config} do
    {_, envelope} = queued("authentication")

    assert {:error, _} =
             Wire.request(%{config | secret: :crypto.strong_rand_bytes(32)}, :deliver, envelope)

    assert {:error, _} = Wire.request(%{config | receiver_id: "other-ledger"}, :deliver, envelope)
    assert {:error, :not_found} = Wire.request(config, :inspect, envelope)
    frame = Wire.encode({:request, 1}, config.secret)
    <<first, rest::binary>> = frame

    assert {:error, :invalid_frame} =
             Wire.decode(<<Bitwise.bxor(first, 1), rest::binary>>, config.secret)

    compressed = :erlang.term_to_binary(List.duplicate("x", 100), [:compressed])
    signed = :crypto.mac(:hmac, :sha256, config.secret, compressed) <> compressed
    assert {:error, :invalid_frame} = Wire.decode(signed, config.secret)
    assert {:error, :invalid_frame} = Wire.decode(:binary.copy(<<0>>, 131_073), config.secret)
  end

  test "signed response with the wrong request nonce is rejected", %{config: config} do
    {_, envelope} = queued("replay")
    {:ok, listener} = :gen_tcp.listen(0, Wire.options() ++ [ip: {127, 0, 0, 1}])
    {:ok, {_, port}} = :inet.sockname(listener)

    peer =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener)
        {:ok, frame} = :gen_tcp.recv(socket, 0, 1_000)
        {:ok, {:request, 1, id, _, action, _}} = Wire.decode(frame, config.secret)

        stale =
          {:response, 1, id, :crypto.strong_rand_bytes(16), action, :crypto.hash(:sha256, frame),
           {:error, :not_found}}

        :ok = :gen_tcp.send(socket, Wire.encode(stale, config.secret))
        :gen_tcp.close(socket)
      end)

    try do
      assert {:error, :unverified_response} =
               Wire.request(%{config | port: port}, :inspect, envelope)

      Task.await(peer)
    after
      :gen_tcp.close(listener)
    end
  end

  test "changed receiver configuration cannot repoint an existing operation", %{
    sender: original,
    config: config
  } do
    {_, envelope} = queued("pin")
    :ok = Supervisor.stop(original)
    {:ok, restarted} = RemoteHost.start_sender(%{config | receiver_id: "replacement-ledger"})
    Process.unlink(restarted)

    try do
      assert [{:error, :receiver_changed}] = Sender.drain()
      assert %{outcome: :uncertain} = Sender.inspect_remote(envelope)
      assert {:error, :not_found} = Wire.request(config, :inspect, envelope)
      assert {:ok, %{attempts: 0, destination: id}} = Sender.local(envelope)
      assert id == config.receiver_id
    after
      Supervisor.stop(restarted)
    end
  end

  test "delivery authority revoked after queueing stops the dispatcher" do
    {_, envelope} = queued("delivery-revoked")
    RemoteHost.set_permission(:sender, :deliver, false)
    assert [{:ok, %{state: :uncertain, last_error: :forbidden}}] = Sender.drain()
    assert %{outcome: :uncertain} = Sender.inspect_remote(envelope)
    RemoteHost.set_permission(:sender, :deliver, true)
    Process.sleep(110)
    assert [{:ok, %{state: :settled, attempts: 2}}] = Sender.drain()
  end

  test "receiver database outage does not stop the sender database", %{
    receiver_pool: receiver_pool,
    config: config
  } do
    {snapshot, envelope} = queued("receiver-database-down")
    :ok = Loom.Postgres.stop_pool(receiver_pool)

    assert [{:ok, %{state: :uncertain, attempts: 1, last_error: :delivery_failed}}] =
             Sender.drain()

    assert {:ok, %{status: :suspended}} =
             Loom.get(RemoteHost.Loom, RemoteHost.context(), snapshot.workflow_id)

    assert {:ok, %{health: :unhealthy}} =
             Wire.request(config, :health, %{
               instance_id: "remote-host",
               scope: RemoteHost.context().scope
             })

    {:ok, _} =
      RemoteHost.start_storage(
        :remote_receiver_test,
        RemoteHost.TestDatabase.config("loom_pg4_remote_receiver_test")
      )

    assert {:error, :not_found} = Wire.request(config, :inspect, envelope)
    Process.sleep(110)

    assert [{:ok, %{state: :settled, attempts: 2, result: %{output: %{"writes" => 1}}}}] =
             Sender.drain()
  end

  test "a live receiver rejects a changed ledger identity before writing", %{config: config} do
    {_, envelope} = queued("replaced-identity")

    receiver_sql(
      "UPDATE loom.receiver_identities SET receiver_id='receiver-33333333333333333333333333333333'",
      []
    )

    assert {:error, :receiver_changed} = Wire.request(config, :deliver, envelope)

    assert {:ok, %{health: :unhealthy}} =
             Wire.request(config, :health, %{
               instance_id: "remote-host",
               scope: RemoteHost.context().scope
             })

    assert {:ok, _, [{0}]} = receiver_sql("SELECT count(*) FROM public.remote_host_documents", [])
    assert {:ok, %{attempts: 0}} = Sender.local(envelope)
  end

  test "a rejected business write leaves no completed receipt", %{config: config} do
    {_, envelope} = queued("business-rollback")

    receiver_sql(
      "ALTER TABLE public.remote_host_documents ADD CONSTRAINT reject_fixture CHECK (draft <> 'Remote draft')",
      []
    )

    try do
      assert {:error, :postgres_error} = Wire.request(config, :deliver, envelope)
      assert {:ok, %{outcome: :running}} = Wire.request(config, :inspect, envelope)

      assert {:ok, _, [{0}]} =
               receiver_sql("SELECT count(*) FROM public.remote_host_documents", [])
    after
      receiver_sql("ALTER TABLE public.remote_host_documents DROP CONSTRAINT reject_fixture", [])
    end

    assert {:ok, %{outcome: :completed, output: %{"writes" => 1}}} =
             Wire.request(config, :deliver, envelope)

    assert {:ok, %{outcome: :completed, output: %{"writes" => 1}}} =
             Wire.request(config, :deliver, envelope)
  end

  defp receiver_sql(sql, params) do
    {:ok, connection} =
      :loom_pg_connection.open(
        RemoteHost.TestDatabase.config("loom_pg4_remote_receiver_test", :admin)
      )

    try do
      :loom_pg_connection.query(connection, sql, params)
    after
      :epgsql.close(connection)
    end
  end

  defp queued(id) do
    {:ok, %{workflow_id: workflow}} = RemoteHost.submit(id)

    {:ok, snapshot} =
      Loom.Testing.await_status(RemoteHost.Loom, RemoteHost.context(), workflow, :suspended)

    {:ok, [row]} = Sender.entries()
    {snapshot, row.envelope}
  end

  defp check(snapshot, action, id) do
    [attempt] = hd(snapshot.steps).attempts
    command = Loom.Workflow.reconciliation(snapshot, "write", attempt.attempt_id, id)
    assert {:ok, receipt} = apply(Loom, action, [RemoteHost.Loom, RemoteHost.context(), command])

    evidence =
      await(fn ->
        {:ok, evidence} =
          Loom.attempt(
            RemoteHost.Loom,
            RemoteHost.context(),
            snapshot.workflow_id,
            "write",
            attempt.attempt_id
          )

        if evidence.reconciliation.status not in [:not_checked, :checking], do: evidence
      end)

    assert {:ok, ^receipt} = apply(Loom, action, [RemoteHost.Loom, RemoteHost.context(), command])
    evidence
  end

  defp await(fun, count \\ 250)
  defp await(_, 0), do: flunk("host check timed out")

  defp await(fun, count) do
    case fun.() do
      nil ->
        Process.sleep(10)
        await(fun, count - 1)

      value ->
        value
    end
  end
end
