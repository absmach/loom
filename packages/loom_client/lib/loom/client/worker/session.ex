# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.Worker.Session do
  @moduledoc false
  use GenServer
  alias Loom.Client.Worker, as: W
  alias Loom.Client.Worker.Journal
  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  def child_spec(args),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [args]}, restart: :temporary}

  @impl true
  def init({opts, entry}) do
    Process.flag(:trap_exit, true)
    send(self(), :step)

    {:ok,
     %{
       opts: opts,
       entry: entry,
       task: nil,
       heartbeat: nil,
       lease_until: now(),
       next_renew: 0,
       cancelled: false,
       cancel_until: nil
     }}
  end

  @impl true
  def format_status(status), do: Map.put(status, :state, :redacted)
  @impl true
  def handle_call(:allowed, _, s), do: {:reply, not s.cancelled and now() < s.lease_until, s}

  def handle_call({:usage, action, fields}, _, s)
      when action in [
             :reserve_usage,
             :capture_usage,
             :journal_begin,
             :journal_commit,
             :stream_emit
           ] do
    reply =
      if action in [:capture_usage, :journal_commit] or
           (not s.cancelled and now() < s.lease_until),
         do: apply(W, action, [s.opts[:client], Map.merge(fields, s.entry["identity"])]),
         else: {:error, :lease_expired}

    {:reply, reply, s}
  end

  # An explicit recovery retry may need a slot currently occupied by a waiting
  # pool claim. Inspect the phase inside this process; never preempt a session
  # that has advanced to start or execute since the runner observed its journal.
  @impl true
  def handle_cast(:yield_claim, %{entry: %{"phase" => "claiming"}, task: nil} = s),
    do: {:stop, :normal, s}

  def handle_cast(:yield_claim, s), do: {:noreply, s}

  @impl true
  def handle_info(:step, %{entry: %{"phase" => "claiming"}} = s) do
    case W.claim(s.opts[:client], Map.merge(s.entry["identity"], Loom.Client.Worker.Runtime.placement(s.opts))) do
      {:ok, %{"envelope" => envelope}} ->
        next(save(s, Map.merge(s.entry, %{"phase" => "starting", "envelope" => envelope})))

      {:error, %{status: 409, response: %{"error" => %{"code" => "claim_conflict"}}}} ->
        :ok = Journal.delete(s.opts[:journal], s.entry["identity"]["attempt_id"])
        {:stop, :normal, s}

      error ->
        failure(s, error)
    end
  end

  def handle_info(:step, %{entry: %{"phase" => "starting"}} = s) do
    case W.start(s.opts[:client], s.entry["identity"]) do
      {:ok, _} ->
        {s, result} = renew(s)

        case result do
          :ok when not s.cancelled ->
            if now() < s.lease_until do
              s = save(s, Map.put(s.entry, "phase", "executing"))
              execute(s, :execute)
            else
              block(s, "lease_expired")
            end

          :transient ->
            later(s)

          _ ->
            block(s, "start_not_authorized")
        end

      error ->
        failure(s, error)
    end
  end

  # A recovered durable intent can only inspect. Never dispatch execute again.
  def handle_info(:step, %{entry: %{"phase" => "executing"}} = s), do: execute(s, :recover)

  def handle_info(:step, %{entry: %{"phase" => "reported"}} = s) do
    case W.complete(s.opts[:client], s.entry["completion"]) do
      {:ok, %{"recorded" => true}} ->
        :ok = Journal.delete(s.opts[:journal], s.entry["identity"]["attempt_id"])
        {:stop, :normal, s}

      error ->
        failure(s, error)
    end
  end

  def handle_info(:renew, %{task: nil} = s), do: {:noreply, s}

  def handle_info(:renew, s) do
    {s, result} = if now() >= s.next_renew, do: renew(s), else: {s, :ok}

    s =
      if result == :denied or s.cancelled or now() >= s.lease_until,
        do: cancel(s, "lease_or_cancellation"),
        else: s

    if s.cancel_until && now() >= s.cancel_until do
      Task.shutdown(s.task, :brutal_kill)
      block(%{s | task: nil}, "cleanup_unknown")
    else
      Process.send_after(self(), :renew, 250)
      {:noreply, s}
    end
  end

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = s) do
    Process.demonitor(ref, [:flush])
    s = %{s | task: nil}
    fields = ~w(outcome output receipt_ref usage_microunits progress retryable retry_after_ms)

    if is_map(result) and Map.has_key?(result, "outcome") and Map.has_key?(result, "output") and
         Map.has_key?(result, "receipt_ref") and Map.keys(result) -- fields == [] do
      body = Map.merge(result, s.entry["identity"])
      next(save(s, Map.merge(s.entry, %{"phase" => "reported", "completion" => body})))
    else
      block(s, "execution_or_recovery_unknown")
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: %Task{ref: ref}} = s),
    do: block(%{s | task: nil}, "callback_lost")

  def handle_info({:callback_timeout, ref}, %{task: %Task{ref: ref}} = s) do
    Task.shutdown(s.task, :brutal_kill)
    block(%{s | task: nil}, "callback_timeout")
  end

  def handle_info({:EXIT, _, _}, s), do: {:noreply, s}
  def handle_info(_, s), do: {:noreply, s}
  @impl true
  def terminate(_, s) do
    if s.task, do: Task.shutdown(s.task, :brutal_kill)
  end

  defp execute(s, mode) do
    envelope = s.entry["envelope"]

    case Map.fetch(s.opts[:operations], {envelope["operation"], envelope["operation_version"]}) do
      {:ok, {module, options}} ->
        session = self()

        task =
          Task.Supervisor.async(s.opts[:tasks], fn ->
            try do
              :loom_trace.span(
                s.opts[:tracing] == true,
                envelope["traceparent"],
                "loom.worker.#{mode}",
                if(mode == :recover, do: :link, else: :parent),
                fn ->
                  case mode do
                    :execute ->
                      module.execute(
                        envelope,
                        %{
                          session: session,
                          identity: s.entry["identity"],
                          client: s.opts[:client]
                        },
                        options
                      )

                    :recover ->
                      Code.ensure_loaded(module)

                      if function_exported?(module, :recover, 2),
                        do:
                          module.recover(
                            envelope,
                            Map.merge(options, %{
                              identity: s.entry["identity"],
                              client: s.opts[:client]
                            })
                          ),
                        else: :unknown
                  end
                end
              )
            rescue
              _ -> :unknown
            catch
              # A journaled sleep or wait ends the attempt; the engine resumes it.
              :throw, {:loom_journal_yield, key} when mode == :execute ->
                %{"outcome" => "yielded", "output" => nil, "receipt_ref" => "loom:yield:" <> key}

              _, _ ->
                :unknown
            end
          end)

        timeout = if mode == :recover, do: 5000, else: 600_000
        Process.send_after(self(), {:callback_timeout, task.ref}, timeout)
        # Recovery is receipt inspection, never permission for a fresh effect.
        if mode == :execute, do: Process.send_after(self(), :renew, 250)
        {:noreply, %{s | task: task}}

      :error ->
        block(s, "adapter_unavailable")
    end
  end

  defp renew(s) do
    s =
      if s.heartbeat do
        s
      else
        sequence = s.entry["sequence"] + 1
        s = save(s, Map.put(s.entry, "sequence", sequence))
        %{s | heartbeat: %{sequence: sequence, started: now()}}
      end

    command = Map.put(s.entry["identity"], "sequence", s.heartbeat.sequence)

    case W.heartbeat(s.opts[:client], command) do
      {:ok,
       %{
         "server_time_unix_ms" => server,
         "lease_until_unix_ms" => expiry,
         "cancel_requested" => cancel
       }} ->
        deadline = s.heartbeat.started + max(0, expiry - server - 500)

        {%{
           s
           | heartbeat: nil,
             lease_until: deadline,
             next_renew: now() + 5000,
             cancelled: s.cancelled or cancel
         }, :ok}

      error ->
        {s, if(transient?(error), do: :transient, else: :denied)}
    end
  end

  defp cancel(%{cancel_until: nil} = s, reason) do
    send(s.task.pid, {:loom_worker_cancel, reason})
    %{s | cancelled: true, cancel_until: now() + Keyword.get(s.opts, :cleanup_timeout_ms, 1000)}
  end

  defp cancel(s, _), do: s

  defp failure(s, error),
    do: if(transient?(error), do: later(s), else: block(s, "command_rejected"))

  defp transient?({:error, %{reason: :transport_error}}), do: true
  defp transient?({:error, %{status: status}}), do: status in [429, 502, 503, 504]
  defp transient?(_), do: false

  defp next(s) do
    send(self(), :step)
    {:noreply, s}
  end

  defp later(s) do
    Process.send_after(self(), :step, 500)
    {:noreply, s}
  end

  defp save(s, entry) do
    :ok = Journal.put(s.opts[:journal], entry)
    %{s | entry: entry}
  end

  defp block(s, reason) do
    s =
      save(
        s,
        Map.merge(s.entry, %{
          "phase" => "blocked",
          "resume_phase" => s.entry["phase"],
          "error" => reason
        })
      )

    {:stop, :normal, s}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
