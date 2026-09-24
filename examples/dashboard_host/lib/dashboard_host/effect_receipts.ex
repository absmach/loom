defmodule DashboardHost.EffectReceipts do
  @moduledoc """
  Host-owned draft mutations and durable receipts. The draft write and its
  receipt share one transaction; cancellation fences that same write boundary.
  This does not fence network calls or claim cleanup of an external executor.
  """
  use GenServer
  @receipts :dashboard_host_effect_receipts
  @drafts :dashboard_host_drafts
  @submissions :dashboard_host_remote_submissions

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    storage = DashboardHost.Storage.backend()

    opened =
      case storage do
        {:postgres, pool} -> Loom.Effects.open({:postgres, pool, "dashboard-host-effects"}, 4096)
        :mnesia -> Loom.Effects.open(@receipts, 4096)
      end

    with {:ok, handle} <- opened,
         :ok <- tables(storage) do
      {:ok, %{effects: handle, storage: storage}}
    else
      error -> {:stop, error}
    end
  end

  @impl true
  def handle_call(:handle, _, state), do: {:reply, state.effects, state}
  def handle_call(:storage, _, state), do: {:reply, state.storage, state}

  def start(envelope), do: unwrap(Loom.Effects.accept(handle(), envelope), envelope)

  def commit(envelope, output) do
    callback =
      case storage() do
        {:postgres, _} ->
          fn tx -> DashboardHost.PostgresEffects.commit(tx, envelope, output) end

        :mnesia ->
          fn ->
            :mnesia.write(@drafts, {:dashboard_draft, key(envelope), output}, :write)
            output
          end
      end

    Loom.Effects.complete(handle(), envelope, callback)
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

  def remember_submission(envelope, result) do
    case storage() do
      {:postgres, pool} ->
        DashboardHost.PostgresEffects.remember_submission(pool, envelope, result)

      :mnesia ->
        remember_mnesia_submission(envelope, result)
    end
  end

  defp remember_mnesia_submission(envelope, result) do
    # Preserve the exact original acknowledgement even if completion wins before
    # native submission policy verifies it. This is separate from final evidence.
    binding = submission_binding(envelope)

    case :mnesia.sync_transaction(fn ->
           case :mnesia.read(@submissions, key(envelope), :write) do
             [] ->
               :mnesia.write({@submissions, key(envelope), {binding, result}})
               result

             [{@submissions, _, {^binding, saved}}] ->
               saved

             _ ->
               nil
           end
         end) do
      {:atomic, saved} ->
        :ok = :mnesia.sync_log()
        saved

      _ ->
        nil
    end
  end

  def submission(envelope) do
    case storage() do
      {:postgres, pool} -> DashboardHost.PostgresEffects.submission(pool, envelope)
      :mnesia -> mnesia_submission(envelope)
    end
  end

  defp mnesia_submission(envelope) do
    binding = submission_binding(envelope)

    case :mnesia.sync_transaction(fn -> :mnesia.read(@submissions, key(envelope)) end) do
      {:atomic, [{@submissions, _, {^binding, saved}}]} -> saved
      _ -> nil
    end
  end

  defp submission_binding(envelope),
    do:
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary(Map.delete(envelope, :result), [:deterministic])
      )

  def document(envelope) do
    case storage() do
      {:postgres, pool} -> DashboardHost.PostgresEffects.document(pool, envelope)
      :mnesia -> mnesia_document(envelope)
    end
  end

  defp mnesia_document(envelope) do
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

  defp storage, do: GenServer.call(__MODULE__, :storage)

  defp tables({:postgres, _}), do: :ok

  defp tables(:mnesia) do
    with :ok <- drafts_table(), do: submissions_table()
  end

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

  defp submissions_table do
    case :mnesia.create_table(@submissions, attributes: [:key, :value], disc_copies: [node()]) do
      {:atomic, :ok} -> :ok
      {:aborted, {:already_exists, @submissions}} -> :ok
      error -> throw(error)
    end

    with :ok <- :mnesia.wait_for_tables([@submissions], 10_000),
         {@submissions, [:key, :value], :set, :disc_copies} <-
           {:mnesia.table_info(@submissions, :record_name),
            :mnesia.table_info(@submissions, :attributes),
            :mnesia.table_info(@submissions, :type),
            :mnesia.table_info(@submissions, :storage_type)} do
      :ok
    else
      _ -> {:error, :incompatible_submissions_table}
    end
  end
end
