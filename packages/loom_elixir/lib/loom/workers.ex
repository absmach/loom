# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Workers do
  @moduledoc """
  Remote worker mailbox. Every request requires current native worker authority.
  Identity comes from the trusted context; a claim is never reassigned. Preserve
  claim IDs and exact completion bodies across lost replies. Expiry requires explicit
  reconciliation. Restart defaults to explicit recovery; eligible remote workflows
  can opt into reattachment. A recorded completion is not a resumed graph.
  """
  for action <- [
        :discover,
        :pending,
        :claim,
        :start,
        :heartbeat,
        :complete,
        :status,
        :runtime_prepare,
        :runtime_bound,
        :runtime_stopped,
        :runtime_status,
        :journal_begin,
        :journal_commit,
        :stream_emit,
        :metadata
      ] do
    def unquote(action)(instance, context, command) do
      try do
        :loom_remote.request(instance, unquote(action), context, command)
      rescue
        _ -> {:error, %{schema_version: 1, code: :unavailable}}
      catch
        :exit, _ -> {:error, %{schema_version: 1, code: :unavailable}}
      end
    end
  end

  for action <- [:presence, :inventory] do
    def unquote(action)(instance, context, command) do
      try do
        :loom_worker_presence.request(instance, unquote(action), context, command)
      rescue
        _ -> {:error, %{schema_version: 1, code: :unavailable}}
      catch
        :exit, _ -> {:error, %{schema_version: 1, code: :unavailable}}
      end
    end
  end

  @doc """
  Waiting discovery over several scopes: calls `discover` (a zero-arity function
  returning a discovery reply) until a reply has attempts, or `wait_ms` passes,
  woken whenever the engine queues a remote attempt in one of `scopes`. A single
  scope's `discover/3` takes `wait_ms` directly.
  """
  def wait_for_attempts(instance, scopes, wait_ms, discover)
      when is_list(scopes) and is_integer(wait_ms) and is_function(discover, 0) do
    found = fn
      {:ok, %{attempts: [_ | _]}} -> true
      {:ok, _} -> false
      _ -> true
    end

    guarded(fn ->
      :loom_remote_wake.wait(
        discover,
        found,
        {:loom_instance.options(instance).instance_id, scopes, wait_ms}
      )
    end)
  end

  @doc false
  def queries(instance, context, command),
    do: guarded(fn -> :loom_run_query.poll(instance, context, command) end)

  @doc false
  def query_answer(instance, context, command),
    do: guarded(fn -> :loom_run_query.answer(instance, context, command) end)

  defp guarded(fun) do
    fun.()
  rescue
    _ -> {:error, %{schema_version: 1, code: :unavailable}}
  catch
    :exit, _ -> {:error, %{schema_version: 1, code: :unavailable}}
  end

  for action <- [:reserve_usage, :capture_usage, :usage_status] do
    def unquote(action)(instance, context, command),
      do: :loom_call_usage.request(instance, unquote(action), context, command)
  end
end
