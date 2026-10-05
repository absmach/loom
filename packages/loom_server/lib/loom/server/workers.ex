defmodule Loom.Server.Workers do
  @moduledoc false
  @actions %{
    "runtime_prepare" => :runtime_prepare,
    "runtime_bound" => :runtime_bound,
    "runtime_stopped" => :runtime_stopped,
    "runtime_status" => :runtime_status,
    "reserve_usage" => :reserve_usage,
    "capture_usage" => :capture_usage,
    "usage_status" => :usage_status,
    "presence" => :presence,
    "discover" => :discover,
    "pending" => :pending,
    "claim" => :claim,
    "start" => :start,
    "heartbeat" => :heartbeat,
    "complete" => :complete,
    "status" => :status
  }
  @fields %{
    "call_id" => :call_id,
    "max_microunits" => :max_microunits,
    "max_tokens" => :max_tokens,
    "microunits" => :microunits,
    "tokens" => :tokens,
    "progress" => :progress,
    "session_id" => :session_id,
    "max_concurrency" => :max_concurrency,
    "active" => :active,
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
      case Map.fetch(native, :progress) do
        {:ok,
         %{"candidate_digest" => candidate, "progress_digest" => progress, "decision" => decision} =
             value}
        when map_size(value) == 3 ->
          Map.put(native, :progress, %{
            candidate_digest: candidate,
            progress_digest: progress,
            decision:
              case decision do
                "repair" -> :repair
                "satisfied" -> :satisfied
                _ -> :invalid
              end
          })

        {:ok, _} ->
          Map.put(native, :progress, :invalid)

        :error ->
          native
      end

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
