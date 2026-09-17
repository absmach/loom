defmodule DashboardHost.EffectReceiptsTest do
  use ExUnit.Case, async: false
  alias DashboardHost.EffectReceipts, as: Receipts

  defp envelope do
    %{
      schema_version: 1,
      instance_id: "fixture",
      scope: %{application: "test", tenant: "test", resource: "test"},
      workflow_id: "race-#{System.unique_integer([:positive])}",
      task_id: "task",
      attempt_id: "attempt",
      operation_id: "operation",
      generation: 1,
      input_digest: String.duplicate("a", 64)
    }
  end

  test "a late completion cannot pass a host cancellation fence" do
    e = envelope()
    Receipts.start(e)
    assert %{outcome: :cancelled} = receipt = Receipts.cancel(e)
    assert Receipts.commit(e, %{"late" => true}) == receipt
    assert Receipts.cancel(e) == receipt
    assert Receipts.lookup(e) == receipt
  end

  test "cancellation returns the original completion when completion wins" do
    e = envelope()
    Receipts.start(e)
    assert %{outcome: :completed} = receipt = Receipts.commit(e, %{"done" => true})
    assert Receipts.cancel(e) == receipt
    assert Receipts.lookup(e) == receipt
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
end
