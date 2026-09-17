defmodule DashboardHost.EffectReceipts do
  @moduledoc """
  Bounded, ephemeral host evidence for recovery demos. Completion and cancellation
  race in one Agent update: the first terminal outcome wins. A real host must put
  this fence and its receipt in the same durable transaction as the external effect.
  Missing evidence stays unknown after restart or eviction; this is not a durable
  external executor or proof of resource cleanup.
  """
  use Agent

  def start_link(_), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  def start(envelope) do
    result = Loom.Operation.result(envelope, :running, %{"state" => "Awaiting completion"})

    Agent.get_and_update(__MODULE__, fn receipts ->
      case Map.fetch(receipts, key(envelope)) do
        {:ok, existing} ->
          {existing, receipts}

        :error ->
          {result, receipts |> Enum.take(255) |> Map.new() |> Map.put(key(envelope), result)}
      end
    end)
  end

  def commit(envelope, output), do: settle(envelope, :completed, output)

  def cancel(envelope),
    do:
      settle(envelope, :cancelled, %{
        "reason" => "The host fenced this operation before completion."
      })

  defp settle(envelope, outcome, output) do
    result =
      Loom.Operation.result(envelope, outcome, output,
        receipt_ref: "fixture-effect-" <> Base.encode16(:crypto.strong_rand_bytes(16))
      )

    Agent.get_and_update(__MODULE__, fn receipts ->
      case Map.get(receipts, key(envelope)) do
        %{outcome: :running} ->
          {result, Map.put(receipts, key(envelope), result)}

        nil ->
          {Loom.Operation.result(envelope, :uncertain, %{
             "reason" => "No host receipt is available."
           }), receipts}

        existing ->
          {existing, receipts}
      end
    end)
  end

  def lookup(envelope), do: Agent.get(__MODULE__, &Map.get(&1, key(envelope)))

  defp key(envelope),
    do:
      Map.take(envelope, [
        :instance_id,
        :scope,
        :workflow_id,
        :task_id,
        :attempt_id,
        :operation_id,
        :generation,
        :input_digest
      ])
end
