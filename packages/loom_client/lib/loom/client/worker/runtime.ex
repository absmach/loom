# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.Worker.Runtime do
  @moduledoc """
  Supervised, engine-independent remote worker. Required options: :name (stable
  atom), :client, :directory (persistent exclusive journal), :operations map keyed
  by {name, version} with {module, options} adapters. :concurrency is 1..16 (default 4).

  Adapters implement execute(envelope, control, options), returning a JSON-keyed
  result with outcome/output/receipt_ref, optional usage_microunits and optional
  boolean retryable (false makes a failed result final under a step retry policy)
  and retry_after_ms (minimum delay before that retry). Check
  allowed?(control) before effects and handle {:loom_worker_cancel, reason}.
  Optional recover(envelope, options) may inspect authoritative effect receipts;
  return :unknown when uncertain. Restart NEVER calls execute for a recorded intent.

  :labels (a map of up to 16 string pairs, such as %{"gpu" => "a100"}) are matched
  against an operation step's `placement`; :instance names this worker for sticky
  definitions (default "node/name"); :build_id names this deployment's build, so
  runs pinned to a build are claimed only by its workers (worker versioning). All
  are sent with discovery and claims.

  :cleanup_timeout_ms bounds cooperative cleanup before killing an adapter task
  (1..30000, default 1000). It must fit within the server cancellation grace.

  status/1 shows active and blocked journal entries. retry_blocked/1 explicitly
  retries receipt delivery or inspection after an operator resolves the cause.
  No command retries mint new identities. No worker credential is stored on disk.
  """
  use Supervisor
  alias Loom.Client.Worker.{Journal, Runner}

  @doc false
  # Worker labels and instance name sent with discovery and claims.
  def placement(opts) do
    base = %{
      "labels" => Map.new(opts[:labels] || %{}, fn {k, v} -> {to_string(k), to_string(v)} end),
      "worker_instance" => opts[:instance] || "#{node()}/#{opts[:name]}"
    }

    if opts[:build_id], do: Map.put(base, "build_id", opts[:build_id]), else: base
  end

  def start_link(opts),
    do: Supervisor.start_link(__MODULE__, protect_secret(opts), name: opts[:name])

  def child_spec(opts),
    do: %{
      id: Keyword.fetch!(opts, :name),
      start: {__MODULE__, :start_link, [protect_secret(opts)]},
      type: :supervisor
    }

  defp protect_secret(opts) do
    Keyword.update!(opts, :client, fn client ->
      if is_binary(client.token),
        do: Map.put(client, :token, fn -> client.token end),
        else: client
    end)
  end

  def ref(name, kind), do: {:global, {__MODULE__, node(), name, kind}}
  def status(name), do: GenServer.call(ref(name, :runner), :status)
  def retry_blocked(name), do: GenServer.call(ref(name, :runner), :retry_blocked)

  def allowed?(%{session: session}) do
    GenServer.call(session, :allowed, 2000)
  catch
    :exit, _ -> false
  end

  @doc """
  Run one journaled sub-step under the claimed attempt (agent step contract).
  `effect` is "read_only", "billable", "idempotent_mutation" or "uncertain_mutation";
  `input` is the JSON the call depends on. A recorded result from an earlier attempt
  is returned without calling `fun`. Otherwise `fun` runs and must return
  `{:ok, result}` or `{:error, result}` (JSON), which is recorded. A raise leaves
  the entry open; the engine then decides recovery from its effect class.
  The operation registration must declare `journaled: true`.
  """
  def step(%{session: session}, key, effect, input, fun) when is_function(fun, 0) do
    begin = %{"key" => key, "effect" => effect, "input" => input}

    case GenServer.call(session, {:usage, :journal_begin, begin}, 5000) do
      {:ok, %{"state" => "completed", "result" => result}} ->
        {:ok, result}

      {:ok, %{"state" => "failed", "result" => result}} ->
        {:error, result}

      {:ok, %{"state" => "new"}} ->
        {outcome, result} =
          case fun.() do
            {:ok, result} -> {"completed", result}
            {:error, result} -> {"failed", result}
          end

        commit = %{"key" => key, "outcome" => outcome, "result" => result}

        # Loom sends back the result as it recorded it, which is what a later
        # attempt reads (string keys, JSON values): return that, so the first run
        # and a replay see the same value. A server before 0.5 sends none.
        case GenServer.call(session, {:usage, :journal_commit, commit}, 5000) do
          {:ok, reply} ->
            recorded = Map.get(reply, "result", result)

            if outcome == "completed" and reply["state"] != "failed",
              do: {:ok, recorded},
              else: {:error, recorded}

          error ->
            error
        end

      error ->
        error
    end
  end

  @doc """
  Pause a journaled operation for `duration_ms` without holding this worker.
  The first call records the sleep and ends the attempt (it does not return); the
  engine offers a new attempt once it is due, where this returns `:ok`.
  """
  def sleep(control, key, duration_ms),
    do: pause(control, %{"key" => key, "kind" => "sleep", "duration_ms" => duration_ms})

  @doc """
  Wait up to `timeout_ms` for a named signal without holding this worker. Returns
  `{:ok, value}` or `:timeout` on the attempt that resumes after it.
  """
  def wait(control, key, signal_name, timeout_ms),
    do:
      pause(control, %{
        "key" => key,
        "kind" => "wait",
        "signal_name" => signal_name,
        "timeout_ms" => timeout_ms
      })

  @doc "Append `data` (JSON) to the run's output stream on `channel`; see `Loom.Stream`."
  def emit(%{session: session}, channel, data),
    do:
      GenServer.call(
        session,
        {:usage, :stream_emit, %{"channel" => channel, "data" => data}},
        5000
      )

  @doc "Start a runtime child declared in this step's `spawn` option; see `Loom.Journal.spawn/4`."
  def spawn(%{session: session}, key, name, input) do
    begin = %{"key" => key, "kind" => "spawn", "child" => name, "input" => input}

    case GenServer.call(session, {:usage, :journal_begin, begin}, 15_000) do
      {:ok, %{"state" => "completed", "result" => result}} -> {:ok, result}
      {:ok, %{"state" => "failed", "result" => result}} -> {:error, result}
      error -> error
    end
  end

  @doc "Answer the request that resumed the wait recorded under `key`; see `Loom.Journal.respond/3`."
  def respond(%{session: session}, key, value) do
    case GenServer.call(
           session,
           {:usage, :journal_begin, %{"key" => key, "kind" => "respond", "input" => value}},
           5000
         ) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc "Join runtime children by spawn key; yields until all have finished. See `Loom.Journal.join/3`."
  def join(control, key, spawn_keys),
    do: pause(control, %{"key" => key, "kind" => "join", "keys" => spawn_keys})

  defp pause(%{session: session}, begin) do
    case GenServer.call(session, {:usage, :journal_begin, begin}, 5000) do
      {:ok, %{"state" => "completed", "wait_outcome" => "timed_out"}} ->
        :timeout

      {:ok, %{"state" => "completed"} = reply} ->
        if begin["kind"] == "sleep", do: :ok, else: {:ok, reply["result"]}

      {:ok, %{"state" => "yield"}} ->
        throw({:loom_journal_yield, begin["key"]})

      error ->
        error
    end
  end

  @doc "Reserve a stable provider call before effects; provider adapters must enforce its maximums."
  def reserve_usage(%{session: session}, call_id, max_microunits, max_tokens),
    do:
      GenServer.call(
        session,
        {:usage, :reserve_usage,
         %{"call_id" => call_id, "max_microunits" => max_microunits, "max_tokens" => max_tokens}},
        2000
      )

  @doc "Capture an authenticated provider receipt; retain and retry this exact report after lost replies."
  def capture_usage(%{session: session}, call_id, microunits, tokens, receipt_ref),
    do:
      GenServer.call(
        session,
        {:usage, :capture_usage,
         %{
           "call_id" => call_id,
           "microunits" => microunits,
           "tokens" => tokens,
           "receipt_ref" => receipt_ref
         }},
        2000
      )

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    client = Keyword.fetch!(opts, :client)
    true = is_binary(client.url) and (is_binary(client.token) or is_function(client.token, 0))
    true = is_integer(Map.get(client, :timeout, 1000)) and Map.get(client, :timeout, 1000) > 0
    true = is_atom(name) and name != nil
    ops = Keyword.fetch!(opts, :operations)
    true = is_map(ops) and map_size(ops) in 1..32

    true =
      Enum.all?(ops, fn
        {{n, v}, {m, o}} -> is_binary(n) and is_binary(v) and is_atom(m) and is_map(o)
        _ -> false
      end)

    # Adapters may need time to stop children and persist cleanup receipts.
    # This never extends execution authority or the server cancellation deadline.
    cleanup_timeout = Keyword.get(opts, :cleanup_timeout_ms, 1000)
    true = is_integer(cleanup_timeout) and cleanup_timeout in 1..30_000

    concurrency = Keyword.get(opts, :concurrency, 4)
    true = concurrency in 1..16

    opts =
      opts
      |> Keyword.put(:concurrency, concurrency)
      |> Keyword.put(:journal, ref(name, :journal))
      |> Keyword.put(:tasks, ref(name, :tasks))
      |> Keyword.put(:sessions, ref(name, :sessions))
      |> Keyword.put(:runner, ref(name, :runner))
      |> Keyword.update!(:client, &Map.put(&1, :timeout, min(Map.get(&1, :timeout, 1000), 1000)))

    Supervisor.init(
      [
        {Journal, opts},
        {Task.Supervisor, name: opts[:tasks]},
        {DynamicSupervisor,
         name: opts[:sessions], strategy: :one_for_one, max_children: concurrency},
        {Runner, opts}
      ],
      strategy: :one_for_all
    )
  end
end

defmodule Loom.Client.Worker.Runner do
  @moduledoc false
  use GenServer
  alias Loom.Client.Worker.{Journal, Session}
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:runner])
  @impl true
  def init(opts) do
    send(self(), :poll)

    {:ok,
     %{
       opts: opts,
       active: %{},
       cursor: "",
       presence_session: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false),
       presence_sequence: 1,
       presence_command: nil,
       presence_due: System.monotonic_time(:millisecond)
     }}
  end

  @impl true
  def format_status(status), do: Map.put(status, :state, :redacted)
  @impl true
  def handle_call(:status, _, s) do
    records = Journal.records(s.opts[:journal])

    {:reply,
     %{
       active: map_size(s.active),
       retained: length(records),
       blocked: Enum.count(records, &(&1["phase"] == "blocked"))
     }, s}
  end

  def handle_call(:retry_blocked, _, s) do
    for e <- Journal.records(s.opts[:journal]), e["phase"] == "blocked" do
      :ok =
        Journal.put(
          s.opts[:journal],
          e |> Map.put("phase", e["resume_phase"]) |> Map.drop(["resume_phase", "error"])
        )
    end

    # Claim-only waiters can fill every local slot while the remote pool is held
    # by a blocked execution. Yield them without discarding their exact claim IDs.
    for {_, pid, _, _} <- DynamicSupervisor.which_children(s.opts[:sessions]),
        is_pid(pid),
        do: GenServer.cast(pid, :yield_claim)

    {:reply, :ok, s}
  end

  @impl true
  def handle_info(:poll, s) do
    s = presence(s)

    records =
      Journal.records(s.opts[:journal])
      |> Enum.sort_by(fn entry ->
        priority = %{"reported" => 0, "executing" => 1, "starting" => 2, "claiming" => 3}
        {Map.get(priority, entry["phase"], 4), entry["identity"]["attempt_id"]}
      end)

    s =
      Enum.reduce(records, s, fn e, acc ->
        if e["phase"] != "blocked", do: launch(acc, e), else: acc
      end)

    s =
      if map_size(s.active) < s.opts[:concurrency] and length(records) < 128 do
        operations =
          Enum.map(s.opts[:operations], fn {{name, v}, _} ->
            %{"operation" => name, "version" => v}
          end)

        case Loom.Client.Worker.discover(
               s.opts[:client],
               Map.merge(
                 %{"operations" => operations, "after_id" => s.cursor, "limit" => 32},
                 Loom.Client.Worker.Runtime.placement(s.opts)
               )
             ) do
          {:ok, %{"attempts" => attempts, "after_id" => cursor}} ->
            Enum.reduce(attempts, %{s | cursor: cursor}, fn attempt, acc ->
              id = attempt["attempt_id"]

              if map_size(acc.active) < acc.opts[:concurrency] and
                   not Enum.any?(records, &(&1["identity"]["attempt_id"] == id)) do
                identity =
                  Map.take(attempt, ["workflow_id", "attempt_id"])
                  |> Map.put(
                    "claim_id",
                    Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
                  )

                entry = %{"identity" => identity, "phase" => "claiming", "sequence" => 0}

                case Journal.put(acc.opts[:journal], entry) do
                  :ok -> launch(acc, entry)
                  _ -> acc
                end
              else
                acc
              end
            end)

          _ ->
            s
        end
      else
        s
      end

    Process.send_after(self(), :poll, 500)
    {:noreply, s}
  end

  def handle_info({:DOWN, ref, :process, _, _}, s),
    do: {:noreply, %{s | active: Map.delete(s.active, ref)}}

  # Observations never gate discovery or extend an execution lease. Preserve the
  # exact sequence/body until acknowledged; a replay cannot renew server presence.
  defp presence(s) do
    now = System.monotonic_time(:millisecond)

    if now >= s.presence_due do
      command =
        s.presence_command ||
          %{
            "session_id" => s.presence_session,
            "sequence" => s.presence_sequence,
            "max_concurrency" => s.opts[:concurrency],
            "active" => map_size(s.active),
            "operations" =>
              Enum.map(s.opts[:operations], fn {{name, version}, _} ->
                %{"operation" => name, "version" => version}
              end)
          }

      case Loom.Client.Worker.presence(s.opts[:client], command) do
        {:ok, _} ->
          %{
            s
            | presence_sequence: s.presence_sequence + 1,
              presence_command: nil,
              presence_due: now + 10_000
          }

        _ ->
          %{s | presence_command: command, presence_due: now + 5000}
      end
    else
      s
    end
  end

  defp launch(s, e) do
    id = e["identity"]["attempt_id"]

    if id in Map.values(s.active) or map_size(s.active) >= s.opts[:concurrency] do
      s
    else
      case DynamicSupervisor.start_child(s.opts[:sessions], {Session, {s.opts, e}}) do
        {:ok, pid} -> %{s | active: Map.put(s.active, Process.monitor(pid), id)}
        _ -> s
      end
    end
  end
end
