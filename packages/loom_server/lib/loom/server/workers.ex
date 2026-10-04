defmodule Loom.Server.Workers do
  @moduledoc false
  @actions %{
    "discover" => :discover,
    "pending" => :pending,
    "claim" => :claim,
    "start" => :start,
    "heartbeat" => :heartbeat,
    "complete" => :complete,
    "status" => :status
  }
  @fields %{
    "operations" => :operations,
    "after_id" => :after_id,
    "limit" => :limit,
    "workflow_id" => :workflow_id,
    "attempt_id" => :attempt_id,
    "claim_id" => :claim_id,
    "sequence" => :sequence,
    "outcome" => :outcome,
    "output" => :output,
    "receipt_ref" => :receipt_ref,
    "usage_microunits" => :usage_microunits
  }
  @outcomes %{
    "completed" => :completed,
    "failed" => :failed,
    "cancelled" => :cancelled,
    "uncertain" => :uncertain
  }
  def request(instance, context, action, body) do
    with {:ok, function} <- Map.fetch(@actions, action),
         true <- Enum.all?(Map.keys(body), &Map.has_key?(@fields, &1)),
         {:ok, command} <- decode(body) do
      apply(Loom.Workers, function, [instance, context, command])
    else
      _ -> {:error, %{code: :invalid_request}}
    end
  end

  defp decode(body) do
    native = Map.new(body, fn {k, v} -> {Map.fetch!(@fields, k), v} end)

    native =
      case Map.fetch(native, :operations) do
        {:ok, ops} when is_list(ops) and length(ops) in 1..32 ->
          converted =
            Enum.map(ops, fn
              %{"operation" => name, "version" => version} = op when map_size(op) == 2 ->
                %{operation: name, version: version}

              _ ->
                :invalid
            end)

          Map.put(native, :operations, converted)

        _ ->
          native
      end

    native =
      case Map.fetch(native, :output) do
        {:ok, output} ->
          case Loom.Server.Command.input(output) do
            {:ok, value} -> Map.put(native, :output, value)
            _ -> Map.put(native, :outcome, :invalid)
          end

        :error ->
          native
      end

    case Map.fetch(native, :outcome) do
      :error ->
        {:ok, native}

      {:ok, value} ->
        case Map.fetch(@outcomes, value) do
          {:ok, outcome} -> {:ok, %{native | outcome: outcome}}
          :error -> :error
        end
    end
  end
end
