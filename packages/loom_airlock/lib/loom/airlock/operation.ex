# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Airlock.Operation do
  @moduledoc """
  Airlock adapter for `Loom.Client.Worker.Runtime`. Required options: `:journal`
  (an exclusively owned persistent Worker.Journal), `:handler` and `:evidence`.

  The handler's `prepare(envelope)` returns `{:ok, %{spec: spec, argv: argv}}`,
  optionally `:import`, `:export`, `:timeout_ms` (at most 600000). A trusted
  host handler may instead return `mode: :callback` and implement
  `perform(envelope, session, control)`, returning a completion map. The adapter
  owns its task lifetime, cancellation, deadline, session renewal and cleanup.
  Callback handlers must persist their product evidence before returning.
  A callback plan may set :cancel_timeout_ms (0..10000, default 0) to receive
  {:loom_worker_cancel, reason} and finish bounded cleanup before being killed.
  Set the worker cleanup timeout and server grace above this bound. A timed-out
  callback remains uncertain; cancellation is never proof of process cleanup.
  For command plans, its
  `result(envelope, exit_status, bounded_output)` returns a worker completion map.
  Only that handler decides what successful product work means.

  `evidence.stopped(session_id)` must return `{:ok, immutable_receipt_ref}` only
  after observing that session and its processes stopped. A stop request alone is
  insufficient. Unknown provisioning/cleanup retains capacity and never reruns argv.
  Keep the journal on persistent storage; it is bound to one Loom service and worker.
  """
  alias Loom.Client.Worker, as: W
  alias Loom.Client.Worker.{Journal, Runtime}
  alias Airlock.Runner

  def execute(envelope, control, opts) do
    id = session_id(envelope)
    entry = %{"identity" => control.identity, "session_id" => id, "phase" => "prepared"}

    with true <- Runtime.allowed?(control),
         :ok <- persist_intent(opts, entry),
         {:ok, %{"runtime_session" => %{"state" => "prepared"}}} <-
           W.runtime_prepare(control.client, Map.put(control.identity, "session_id", id)),
         {:ok, plan} <- opts.handler.prepare(envelope),
         true <- valid_plan?(plan),
         true <- Runtime.allowed?(control),
         {:ok, session} <-
           Runner.start_session(Map.merge(plan.spec, %{session_id: id, cleanup_evidence: true})) do
      if session.id != id do
        Runner.stop_session(session)
        :unknown
      else
        run(envelope, control, opts, plan, session, entry)
      end
    else
      _ ->
        # A failed reply can still have created a sandbox. Retire this invocation
        # durably; recovery may inspect/stop it but must never provision again.
        if find(opts.journal, envelope["attempt_id"]),
          do: Journal.put(opts.journal, Map.put(entry, "phase", "finishing"))

        :unknown
    end
  end

  defp persist_intent(opts, entry) do
    case Journal.put(opts.journal, entry) do
      {:error, :journal_full} ->
        # Reclaim only receipts the service confirms completed AND stopped.
        # Never evict unresolved work, and never replay a provision/model call.
        Loom.Airlock.Maintenance.prune_completed(opts)
        Journal.put(opts.journal, entry)

      result ->
        result
    end
  end

  @doc "Resolve an existing durable session's claim for a trusted gateway policy."
  def binding(journal, client, attempt_id) do
    case find(journal, attempt_id) do
      %{"identity" => identity} -> {:ok, %{client: client, identity: identity}}
      nil -> {:error, :not_found}
    end
  end

  def recover(envelope, opts) do
    case find(opts.journal, envelope["attempt_id"]) do
      nil ->
        # Provisioning is ordered after runtime_prepare. An expired claim with
        # no server-side runtime binding proves this adapter never provisioned.
        case W.runtime_status(opts.client, opts.identity) do
          {:ok, %{"allowed" => false, "runtime_session" => nil}} ->
            result = %{
              "outcome" => "failed",
              "output" => %{"reason" => "runtime_not_prepared"},
              "receipt_ref" => "not-prepared-" <> envelope["attempt_id"],
              "usage_microunits" => 0
            }

            Code.ensure_loaded(opts.evidence)

            if not function_exported?(opts.evidence, :not_started, 2) or
                 opts.evidence.not_started(envelope, result) == :ok, do: result, else: :unknown

          _ ->
            :unknown
        end

      entry ->
        recover_entry(entry, opts)
    end
  end

  # Scheduled recovery only inspects known bindings. It cannot replay execute.
  def recover_entry(entry, opts) do
    with {:ok, %{"allowed" => allowed, "runtime_session" => runtime}} <-
           W.runtime_status(opts.client, entry["identity"]),
         true <-
           is_map(runtime) and
             (runtime["state"] == "stopped" or
                (runtime["state"] in ["prepared", "running"] and
                   (not allowed or entry["phase"] in ["finishing", "stopped"]))),
         :ok <- stop_existing(entry, runtime),
         {:ok, _} <- acknowledge_stop(entry, opts) do
      entry["result"] ||
        %{
          "outcome" => "uncertain",
          "output" => nil,
          "receipt_ref" => "stopped-" <> entry["session_id"]
        }
    else
      _ -> :unknown
    end
  end

  defp run(envelope, control, opts, plan, session, entry) do
    binding = Map.put(control.identity, "session_id", session.id)

    with {:ok, _} <- W.runtime_bound(control.client, binding),
         :ok <- Journal.put(opts.journal, Map.put(entry, "phase", "running")),
         true <- Runtime.allowed?(control),
         :ok <- transfer(:import, plan, session),
         result <- perform(envelope, control, opts, plan, session) do
      completion =
        case result do
          {:completion, completion} when is_map(completion) ->
            completion

          {:exit, code, output} ->
            case transfer(:export, plan, session) do
              :ok -> opts.handler.result(envelope, code, output)
              _ -> nil
            end

          :cancelled ->
            %{"outcome" => "cancelled", "output" => nil, "receipt_ref" => "cancel-" <> session.id}

          _ ->
            nil
        end

      if is_map(completion) do
        entry = Map.merge(entry, %{"phase" => "finishing", "result" => completion})
        :ok = Journal.put(opts.journal, entry)
        Runner.stop_session(session)

        case acknowledge_stop(entry, Map.put(opts, :client, control.client)) do
          {:ok, _} -> completion
          _ -> :unknown
        end
      else
        Journal.put(opts.journal, Map.put(entry, "phase", "finishing"))
        Runner.stop_session(session)
        :unknown
      end
    else
      _ ->
        # Cancellation can arrive between provider creation and runtime_bound.
        # No callback has started here; retain that cancellation before cleanup.
        completion =
          if not Runtime.allowed?(control),
            do: %{
              "outcome" => "cancelled",
              "output" => nil,
              "receipt_ref" => "cancel-" <> session.id
            }

        entry = Map.put(entry, "phase", "finishing")
        entry = if completion, do: Map.put(entry, "result", completion), else: entry
        Journal.put(opts.journal, entry)
        Runner.stop_session(session)

        case acknowledge_stop(entry, Map.put(opts, :client, control.client)) do
          {:ok, _} when is_map(completion) -> completion
          _ -> :unknown
        end
    end
  end

  defp perform(envelope, control, opts, %{mode: :callback} = plan, session) do
    task =
      Task.async(fn ->
        try do
          opts.handler.perform(envelope, session, control)
        rescue
          _ -> :unknown
        catch
          _, _ -> :unknown
        end
      end)

    try do
      await_callback(
        task,
        control,
        deadline(plan),
        session,
        System.monotonic_time(:millisecond),
        Map.get(plan, :cancel_timeout_ms, 0)
      )
    after
      Task.shutdown(task, :brutal_kill)
    end
  end

  defp perform(_envelope, control, _opts, plan, session) do
    with {:ok, handle} <-
           Runner.stream(
             session,
             plan.argv,
             Keyword.put_new(Map.get(plan, :stream_options, []), :process_group, true)
           ) do
      monitor = Runner.monitor_stream(handle)

      try do
        collect(handle, control, deadline(plan), "", session, System.monotonic_time(:millisecond))
      after
        demonitor(monitor)
        Runner.close(handle)
      end
    else
      _ -> :unknown
    end
  end

  defp await_callback(task, control, deadline, session, next_renew, cancel_timeout) do
    now = System.monotonic_time(:millisecond)
    renewal = if now >= next_renew, do: Runner.renew_ownership(session), else: :ok
    next_renew = if now >= next_renew, do: now + 5000, else: next_renew

    if now >= deadline or renewal not in [:ok, {:error, :not_supported}] or
         not Runtime.allowed?(control) do
      if cancel_timeout > 0 do
        send(task.pid, {:loom_worker_cancel, :authority_or_deadline})

        case Task.yield(task, cancel_timeout) do
          {:ok, result} when is_map(result) ->
            # Preserve the handler's observed output/usage receipt. Dropping it
            # leaves a cancelled attempt with an unsettled budget forever.
            {:completion, Map.put(result, "outcome", "cancelled")}

          _ ->
            Task.shutdown(task, :brutal_kill)
            :unknown
        end
      else
        Task.shutdown(task, :brutal_kill)
        :cancelled
      end
    else
      case Task.yield(task, 100) do
        {:ok, result} -> {:completion, result}
        {:exit, _} -> :unknown
        nil -> await_callback(task, control, deadline, session, next_renew, cancel_timeout)
      end
    end
  end

  defp stop_existing(_, %{"state" => "stopped"}), do: :ok

  defp stop_existing(entry, _) do
    case Runner.attach(entry["session_id"]) do
      {:ok, session} -> Runner.stop_session(session)
      # independent evidence callback still must prove stop
      {:error, :not_found} -> :ok
      _ -> :unknown
    end
  end

  defp acknowledge_stop(entry, opts) do
    with {:ok, receipt} when is_binary(receipt) <- opts.evidence.stopped(entry["session_id"]),
         {:ok, reply} <-
           W.runtime_stopped(
             opts.client,
             Map.merge(entry["identity"], %{
               "session_id" => entry["session_id"],
               "receipt_ref" => receipt
             })
           ),
         :ok <- Journal.put(opts.journal, Map.put(entry, "phase", "stopped")) do
      {:ok, reply}
    end
  end

  defp collect(handle, control, deadline, output, session, next_renew) do
    now = System.monotonic_time(:millisecond)
    renewal = if now >= next_renew, do: Runner.renew_ownership(session), else: :ok
    next_renew = if now >= next_renew, do: now + 5000, else: next_renew
    token = handle.token

    if now >= deadline or renewal not in [:ok, {:error, :not_supported}] or
         not Runtime.allowed?(control) do
      Runner.signal(handle, :kill)
      :cancelled
    else
      receive do
        {^token, {:data, {_, bytes}}} when is_binary(bytes) ->
          collect(handle, control, deadline, append(output, bytes), session, next_renew)

        {^token, {:data, bytes}} when is_binary(bytes) ->
          collect(handle, control, deadline, append(output, bytes), session, next_renew)

        {^token, {:exit_status, code}} ->
          {:exit, code, output}

        {^token, {:runner_error, _}} ->
          :unknown

        {:DOWN, _, :process, owner, _} when owner == handle.owner ->
          :unknown

        {:loom_worker_cancel, _} ->
          Runner.signal(handle, :kill)
          :cancelled
      after
        100 -> collect(handle, control, deadline, output, session, next_renew)
      end
    end
  end

  defp demonitor(nil), do: :ok
  defp demonitor(ref), do: Process.demonitor(ref, [:flush])
  defp append(a, b), do: binary_part(a <> b, 0, min(byte_size(a) + byte_size(b), 4096))
  defp deadline(p), do: System.monotonic_time(:millisecond) + Map.get(p, :timeout_ms, 60_000)

  defp valid_plan?(%{spec: spec, mode: :callback} = p),
    do:
      is_map(spec) and Map.get(p, :timeout_ms, 60_000) in 1..600_000 and
        Map.get(p, :cancel_timeout_ms, 0) in 0..10_000

  defp valid_plan?(%{spec: spec, argv: argv} = p),
    do:
      is_map(spec) and is_list(argv) and argv != [] and length(argv) <= 64 and
        Enum.all?(argv, &is_binary/1) and Map.get(p, :timeout_ms, 60_000) in 1..600_000

  defp valid_plan?(_), do: false

  defp transfer(which, plan, session) do
    case Map.get(plan, which) do
      nil ->
        :ok

      path when is_binary(path) ->
        apply(Runner, if(which == :import, do: :import_workspace, else: :export_workspace), [
          session,
          path
        ])

      _ ->
        :invalid
    end
  end

  defp find(journal, id),
    do: Enum.find(Journal.records(journal), &(&1["identity"]["attempt_id"] == id))

  @doc "Stable session identity for a scoped operation attempt."
  def session_id(envelope) do
    encoded =
      Jason.encode!([
        envelope["instance_id"],
        envelope["scope"]["application"],
        envelope["scope"]["tenant"],
        envelope["scope"]["resource"],
        envelope["attempt_id"]
      ])

    <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4),
      e::binary-size(12), _::binary>> =
      :crypto.hash(:sha256, encoded) |> Base.encode16(case: :lower)

    Enum.join([a, b, c, d, e], "-")
  end
end
