defmodule DashboardHost.EffectReceipts do
  @moduledoc """
  Bounded, ephemeral host evidence for the lost-response demo. A real host must
  commit its effect and receipt together in durable host storage. Missing evidence
  stays unknown, including after this fixture process restarts or evicts a receipt.
  """
  use Agent

  def start_link(_), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  def commit(envelope, output) do
    result =
      Loom.Operation.result(envelope, :completed, output,
        receipt_ref: "fixture-effect-" <> Base.encode16(:crypto.strong_rand_bytes(16))
      )

    Agent.get_and_update(__MODULE__, fn receipts ->
      case Map.fetch(receipts, key(envelope)) do
        {:ok, existing} ->
          {existing, receipts}

        :error ->
          {result, receipts |> Enum.take(255) |> Map.new() |> Map.put(key(envelope), result)}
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
