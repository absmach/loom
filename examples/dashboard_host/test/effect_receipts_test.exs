# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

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

  test "original acknowledgement survives concurrent replay and rejects changed binding" do
    e = envelope()
    result = Receipts.start(e) |> Map.put(:remote_ref, "original")

    results =
      1..8
      |> Enum.map(fn _ -> Task.async(fn -> Receipts.remember_submission(e, result) end) end)
      |> Task.await_many()

    assert Enum.all?(results, &(&1 == result))
    assert Receipts.remember_submission(e, %{result | remote_ref: "replacement"}) == result
    assert Receipts.remember_submission(%{e | generation: 2}, result) == nil
    assert Receipts.submission(%{e | generation: 2}) == nil
    assert Receipts.submission(Map.put(e, :result, result)) == result
  end

  test "invalid output rolls back the business write with the completion receipt" do
    e = envelope()
    assert %{outcome: :running} = Receipts.start(e)

    assert %{outcome: :uncertain} =
             Receipts.commit(e, %{"too_large" => String.duplicate("x", 5000)})

    assert Receipts.document(e) == nil
    assert %{outcome: :running} = Receipts.lookup(e)
    assert %{outcome: :completed} = Receipts.commit(e, %{"valid" => "value\u0000with NUL"})
    assert Receipts.document(e) == %{"valid" => "value\u0000with NUL"}
  end

  @tag :postgres
  test "rejected SQL draft write leaves only running evidence and can be retried" do
    {:ok, connection} =
      :loom_pg_connection.open(DashboardHost.TestDatabase.config("loom_pg4_dashboard_test"))

    e = envelope()
    assert %{outcome: :running} = Receipts.start(e)

    key =
      :erlang.term_to_binary(Map.take(e, [:instance_id, :scope, :operation_id]), [
        :deterministic
      ])

    sql =
      "ALTER TABLE public.dashboard_host_drafts ADD CONSTRAINT reject_fixture CHECK " <>
        "(operation_key <> decode('" <> Base.encode16(key) <> "','hex'))"

    try do
      {:ok, _, _} = :loom_pg_connection.query(connection, sql, [])
      assert %{outcome: :uncertain} = Receipts.commit(e, %{"rejected" => true})
      assert Receipts.document(e) == nil
      assert %{outcome: :running} = Receipts.lookup(e)
    after
      :loom_pg_connection.query(
        connection,
        "ALTER TABLE public.dashboard_host_drafts DROP CONSTRAINT IF EXISTS reject_fixture",
        []
      )

      :epgsql.close(connection)
    end

    assert %{outcome: :completed} = saved = Receipts.commit(e, %{"accepted" => true})
    assert Receipts.commit(e, %{"duplicate" => true}) == saved
    assert Receipts.document(e) == %{"accepted" => true}
  end
end
