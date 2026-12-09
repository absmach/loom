# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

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
    "status" => :status,
    "journal_begin" => :journal_begin,
    "journal_commit" => :journal_commit,
    "stream_emit" => :stream_emit,
    "metadata" => :metadata,
    "queries" => :queries,
    "query_answer" => :query_answer
  }
  @fields %{
    "call_id" => :call_id,
    "max_microunits" => :max_microunits,
    "max_tokens" => :max_tokens,
    "rate_limits" => :rate_limits,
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
    "usage_microunits" => :usage_microunits,
    "retryable" => :retryable,
    "key" => :key,
    "kind" => :kind,
    "duration_ms" => :duration_ms,
    "signal_name" => :signal_name,
    "timeout_ms" => :timeout_ms,
    "child" => :child,
    "detached" => :detached,
    "output_schema" => :output_schema,
    "question" => :question,
    "answer_schema" => :answer_schema,
    "signal_schema" => :signal_schema,
    "channel" => :channel,
    "data" => :data,
    "keys" => :keys,
    "effect" => :effect,
    "input" => :input,
    "result" => :result,
    "retry_after_ms" => :retry_after_ms,
    "labels" => :labels,
    "worker_instance" => :worker_instance,
    "build_id" => :build_id,
    "push" => :push,
    "event_type" => :event_type,
    "until_unix_ms" => :until_unix_ms,
    "filter" => :filter,
    "updates" => :updates,
    "attempts" => :attempts,
    "wait_ms" => :wait_ms,
    "query_id" => :query_id,
    "limiter" => :limiter,
    "limit_key" => :limit_key,
    "units" => :units,
    "acquired_key" => :acquired_key,
    "store" => :store,
    "memory_key" => :memory_key,
    "branches" => :branches,
    "prefix" => :prefix,
    "after" => :after,
    "ttl_ms" => :ttl_ms,
    "name" => :name,
    "comment" => :comment,
    "expected_revision" => :expected_revision,
    "value" => :value,
    "cache" => :cache,
    "circuit_breaker" => :circuit_breaker,
    "compensate" => :compensate,
    "retry" => :retry,
    "error" => :error
  }
  @outcomes %{
    "completed" => :completed,
    "failed" => :failed,
    "cancelled" => :cancelled,
    "uncertain" => :uncertain,
    "yielded" => :yielded,
    "retry" => :retry
  }
  # A worker principal: an optional "scope" selects one of the credential's granted scopes. Without
  # it, discovery by a multi-scope credential walks every granted scope and labels each candidate.
  def request(instance, %{context: _} = principal, action, body) do
    {scope, body} = Map.pop(body, "scope")

    if action == "discover" and is_nil(scope) and Loom.Server.Access.multi_scope?(principal) do
      discover_all(instance, principal, body)
    else
      with {:ok, context} <- Loom.Server.Access.scoped_context(principal, scope),
           do: request(instance, context, action, body)
    end
  end

  def request(instance, context, action, body) do
    with {:ok, function} <- Map.fetch(@actions, action),
         true <- Enum.all?(Map.keys(body), &Map.has_key?(@fields, &1)),
         {:ok, command} <- decode(body) do
      apply(Loom.Workers, function, [instance, context, command])
    else
      _ -> {:error, %{code: :invalid_request}}
    end
  end

  # Cursors are per scope: paging a multi-scope discovery needs an explicit "scope".
  # With "wait_ms", one wait covers every granted scope (:loom_remote_wake).
  defp discover_all(instance, principal, body) do
    {wait, body} = Map.pop(body, "wait_ms", 0)

    if is_integer(wait) and wait in 1..25_000 do
      Loom.Workers.wait_for_attempts(
        instance,
        Loom.Server.Access.scopes(principal),
        wait,
        fn -> discover_scopes(instance, principal, body) end
      )
    else
      if wait in [0, nil],
        do: discover_scopes(instance, principal, body),
        else: {:error, %{code: :invalid_request}}
    end
  end

  defp discover_scopes(instance, principal, body) do
    limit = Map.get(body, "limit", 32)

    if Map.get(body, "after_id", "") not in ["", nil] or not is_integer(limit) or
         limit not in 1..64 do
      {:error, %{code: :invalid_request}}
    else
      principal
      |> Loom.Server.Access.scopes()
      |> Enum.reduce_while({[], true}, fn scope, {found, complete} ->
        remaining = limit - length(found)

        if remaining <= 0 do
          {:halt, {found, false}}
        else
          context = %{principal.context | scope: scope}

          case request(instance, context, "discover", Map.put(body, "limit", remaining)) do
            {:ok, page} ->
              items = Enum.map(page.attempts, &Map.put(&1, :scope, scope))
              {:cont, {found ++ items, complete and page.scan_complete}}

            error ->
              {:halt, error}
          end
        end
      end)
      |> case do
        {found, complete} when is_list(found) ->
          {:ok, %{schema_version: 1, attempts: found, scan_complete: complete, after_id: ""}}

        error ->
          error
      end
    end
  end

  @doc false
  # A journal begin as a worker sends it, without attempt identity (replay checks).
  def journal_request(body) when is_map(body) do
    if Enum.all?(Map.keys(body), &Map.has_key?(@fields, &1)), do: decode(body), else: :error
  end

  @json_fields [
    :input,
    :value,
    :branches,
    :result,
    :data,
    :push,
    :filter,
    :updates,
    :question,
    :answer_schema,
    :signal_schema
  ]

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
      case Map.fetch(native, :kind) do
        {:ok, kind} ->
          Map.put(
            native,
            :kind,
            Map.get(
              %{
                "call" => :call,
                "sleep" => :sleep,
                "wait" => :wait,
                "spawn" => :spawn,
                "join" => :join,
                "respond" => :respond,
                "event" => :event,
                "continue" => :continue,
                "token" => :token,
                "receive" => :receive,
                "rate_limit" => :rate_limit,
                "rate_limit_settle" => :rate_limit_settle,
                "wait_any" => :wait_any,
                "memory_get" => :memory_get,
                "memory_list" => :memory_list,
                "score" => :score,
                "memory_put" => :memory_put,
                "memory_delete" => :memory_delete,
                "patch" => :patch,
                "ask" => :ask
              },
              kind,
              :invalid
            )
          )

        :error ->
          native
      end

    # Stable-call reservations may take shared rate limit units: fixed field names.
    native =
      case Map.fetch(native, :rate_limits) do
        {:ok, limits} when is_list(limits) ->
          Map.put(native, :rate_limits, Enum.map(limits, &rate_limit/1))

        {:ok, _} ->
          Map.put(native, :rate_limits, :invalid)

        :error ->
          native
      end

    # Journal entries: a fixed effect vocabulary and JSON input/result values.
    native =
      case Map.fetch(native, :effect) do
        {:ok, effect} ->
          case Enum.find(
                 ~w(read_only billable idempotent_mutation uncertain_mutation)a,
                 &(Atom.to_string(&1) == effect)
               ) do
            nil -> Map.put(native, :effect, :invalid)
            atom -> Map.put(native, :effect, atom)
          end

        :error ->
          native
      end

    native =
      Enum.reduce(@json_fields, native, fn field, acc ->
        case Map.fetch(acc, field) do
          {:ok, value} ->
            case Loom.Server.Command.input(value) do
              {:ok, converted} -> Map.put(acc, field, converted)
              _ -> Map.put(acc, field, :invalid)
            end

          :error ->
            acc
        end
      end)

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

  @rate_limit_fields %{
    "limiter" => :limiter,
    "units" => :units,
    "limit_key" => :limit_key,
    "settle" => :settle
  }
  defp rate_limit(limit) when is_map(limit) do
    if Enum.all?(Map.keys(limit), &Map.has_key?(@rate_limit_fields, &1)) do
      Map.new(limit, fn
        {"settle", "tokens"} -> {:settle, :tokens}
        {"settle", _} -> {:settle, :invalid}
        {k, v} -> {Map.fetch!(@rate_limit_fields, k), v}
      end)
    else
      :invalid
    end
  end

  defp rate_limit(_), do: :invalid
end
