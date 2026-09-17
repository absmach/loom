defmodule DashboardHost.EffectReceipts do
  @moduledoc """
  Host-owned Mnesia draft mutations and durable receipts. The draft write and its
  receipt share one transaction; cancellation fences that same write boundary.
  This does not fence network calls or claim cleanup of an external executor.
  """
  use GenServer
  @receipts :dashboard_host_effect_receipts
  @drafts :dashboard_host_drafts

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    with {:ok, handle} <- Loom.Effects.open(@receipts, 4096),
         :ok <- drafts_table() do
      {:ok, handle}
    else
      error -> {:stop, error}
    end
  end

  @impl true
  def handle_call(:handle, _, handle), do: {:reply, handle, handle}

  def start(envelope), do: unwrap(Loom.Effects.accept(handle(), envelope), envelope)

  def commit(envelope, output) do
    Loom.Effects.complete(handle(), envelope, fn ->
      :mnesia.write(@drafts, {:dashboard_draft, key(envelope), output}, :write)
      output
    end)
    |> unwrap(envelope)
  end

  def cancel(envelope), do: unwrap(Loom.Effects.cancel(handle(), envelope), envelope)

  def lookup(envelope) do
    # Native completion policy adds :result to the original envelope.
    case Loom.Effects.inspect(handle(), Map.delete(envelope, :result)) do
      {:ok, result} -> result
      {:error, _} -> nil
    end
  end

  def document(envelope) do
    case :mnesia.sync_transaction(fn -> :mnesia.read(@drafts, key(envelope), :read) end) do
      {:atomic, [{:dashboard_draft, _, output}]} -> output
      _ -> nil
    end
  end

  defp unwrap({:ok, result}, _), do: result

  defp unwrap({:error, _}, envelope),
    do:
      Loom.Operation.result(envelope, :uncertain, %{
        "reason" => "No verified host evidence is available."
      })

  defp handle, do: GenServer.call(__MODULE__, :handle)
  defp key(envelope), do: Map.take(envelope, [:instance_id, :scope, :operation_id])

  defp drafts_table do
    case :mnesia.create_table(@drafts,
           record_name: :dashboard_draft,
           attributes: [:key, :output],
           type: :set,
           disc_copies: [node()]
         ) do
      {:atomic, :ok} -> :ok
      {:aborted, {:already_exists, @drafts}} -> :ok
      error -> throw(error)
    end

    with :ok <- :mnesia.wait_for_tables([@drafts], 10_000),
         {:dashboard_draft, [:key, :output], :set, :disc_copies} <-
           {:mnesia.table_info(@drafts, :record_name), :mnesia.table_info(@drafts, :attributes),
            :mnesia.table_info(@drafts, :type), :mnesia.table_info(@drafts, :storage_type)} do
      :ok
    else
      _ -> {:error, :incompatible_drafts_table}
    end
  end
end
