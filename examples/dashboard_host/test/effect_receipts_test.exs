defmodule DashboardHost.EffectReceiptsTest do
  use ExUnit.Case, async: false
  alias DashboardHost.EffectReceipts, as: Receipts

  defp envelope do
    {:ok, digest} = :loom_protocol.digest(:payload, %{schema_version: 1, value: %{}})

    %{
      schema_version: 1,
      instance_id: "fixture",
      scope: %{application: "test", tenant: "test", resource: "test"},
      workflow_id: "race-#{System.unique_integer([:positive])}",
      task_id: "task",
      attempt_id: "attempt",
      operation_id: "operation-#{System.unique_integer([:positive])}",
      operation: "fixture.draft",
      operation_version: "1",
      effect: :idempotent_mutation,
      deadline_unix_ms: System.system_time(:millisecond) + 60_000,
      max_output_bytes: 4096,
      input: %{},
      generation: 1,
      input_digest: digest
    }
  end

  test "a late completion cannot pass a host cancellation fence" do
    e = envelope()
    Receipts.start(e)
    assert %{outcome: :cancelled} = receipt = Receipts.cancel(e)
    assert Receipts.commit(e, %{"late" => true}) == receipt
    assert Receipts.cancel(e) == receipt
    assert Receipts.lookup(e) == receipt
    assert Receipts.document(e) == nil
  end

  test "cancellation returns the original completion when completion wins" do
    e = envelope()
    Receipts.start(e)
    assert %{outcome: :completed} = receipt = Receipts.commit(e, %{"done" => true})
    assert Receipts.cancel(e) == receipt
    assert Receipts.lookup(e) == receipt
    assert Receipts.document(e) == %{"done" => true}
  end

  test "concurrent completion and cancellation converge to one host receipt" do
    for _ <- 1..20 do
      e = envelope()
      Receipts.start(e)
      parent = self()

      jobs =
        for action <- [:complete, :cancel] do
          Task.async(fn ->
            send(parent, {:ready, self()})
            receive do: (:go -> :ok)

            case action do
              :complete -> Receipts.commit(e, %{"done" => true})
              :cancel -> Receipts.cancel(e)
            end
          end)
        end

      for _ <- jobs do
        assert_receive {:ready, _}
      end

      for job <- jobs, do: send(job.pid, :go)
      [first, second] = Task.await_many(jobs)
      assert first == second
      assert first.outcome in [:completed, :cancelled]
      assert Receipts.lookup(e) == first

      assert Receipts.document(e) ==
               if(first.outcome == :completed, do: %{"done" => true}, else: nil)
    end
  end

  test "missing or mismatched evidence never proves cancellation or completion" do
    e = envelope()
    assert %{outcome: :uncertain} = Receipts.cancel(e)
    assert %{outcome: :uncertain} = Receipts.commit(e, %{"late" => true})
    Receipts.start(e)
    assert %{outcome: :uncertain} = Receipts.cancel(%{e | generation: 2})
    assert %{outcome: :running} = Receipts.lookup(e)
  end

  test "host receipt service restart preserves the mutation and cancellation fence" do
    done = envelope()
    stopped = envelope()
    Receipts.start(done)
    Receipts.start(stopped)
    completed = Receipts.commit(done, %{"durable" => true})
    cancelled = Receipts.cancel(stopped)
    :ok = Supervisor.terminate_child(DashboardHost.Supervisor, Receipts)
    {:ok, _} = Supervisor.restart_child(DashboardHost.Supervisor, Receipts)
    assert Receipts.lookup(done) == completed
    assert Receipts.document(done) == %{"durable" => true}
    assert Receipts.commit(stopped, %{"late" => true}) == cancelled
    assert Receipts.document(stopped) == nil
  end

  test "remote admission policy verifies its durable acknowledgement after completion" do
    e =
      Map.merge(envelope(), %{
        operation: "fixture.remote",
        input: %{"workflow" => %{"mode" => "remote"}}
      })

    {:ok, digest} = :loom_protocol.digest(:payload, %{schema_version: 1, value: e.input})
    e = %{e | input_digest: digest}
    acknowledgement = DashboardHost.RemoteOperation.submit(e, %{})
    assert acknowledgement.outcome == :running
    Process.sleep(350)
    assert Receipts.lookup(e).outcome == :completed
    assert Receipts.submission(e) == acknowledgement
    context = DashboardHost.Demo.context()

    assert DashboardHost.Policy.authorize(
             :submit_complete,
             context,
             Map.put(e, :result, acknowledgement),
             %{}
           ) == :allow

    forged = %{acknowledgement | receipt_ref: "forged"}

    assert DashboardHost.Policy.authorize(
             :submit_complete,
             context,
             Map.put(e, :result, forged),
             %{}
           ) == :deny

    forged_unknown = %{
      acknowledgement
      | outcome: :uncertain,
        receipt_ref: "forged",
        remote_ref: "other-work"
    }

    assert DashboardHost.Policy.authorize(
             :submit_complete,
             context,
             Map.put(e, :result, forged_unknown),
             %{}
           ) == :deny

    wrong_reference = %{acknowledgement | remote_ref: "other-work"}

    assert DashboardHost.Policy.authorize(
             :submit_complete,
             context,
             Map.put(e, :result, wrong_reference),
             %{}
           ) == :deny
  end
end
