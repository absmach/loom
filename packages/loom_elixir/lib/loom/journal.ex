# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Journal.RetryAfter do
  @moduledoc """
  Raise inside a journaled call with a `retry:` policy when the provider said how
  long to wait, for example in a 429's `Retry-After`:

      raise Loom.Journal.RetryAfter, retry_after_ms: 30_000, message: "rate limited"

  Loom waits that long (at most 24 hours), or the policy's backoff if it is longer.
  """
  defexception [:retry_after_ms, message: "the provider asked to try again later"]
end

defmodule Loom.Journal do
  @moduledoc """
  Durable sub-steps inside a journaled operation (agent step contract).

  Register the operation with `journaled: true`. That is your attestation that every
  external effect of the operation goes through `step/5`. Inside `execute/2`:

      def execute(envelope, options) do
        {:ok, plan} = Loom.Journal.step(options, "plan", :billable, envelope.input, fn ->
          {:ok, MyLLM.plan(envelope.input)}
        end)
        ...
      end

  A completed or failed entry recorded by an earlier attempt of the same step is
  returned without running `fun`, so a retried or recovered attempt skips work it
  already did. `fun` returns `{:ok, result}` or `{:error, result}`; both are recorded
  (JSON values, `:null` for null, at most 64 KiB each and 1 MiB per step, 256 entries).
  Keys must be stable and unique within the step; asking for a recorded key with a
  different effect or input returns `journal_divergence`.

  If the worker is lost and every open entry is `:read_only` or
  `:idempotent_mutation`, the engine starts the next attempt automatically. An open
  `:billable` or `:uncertain_mutation` entry suspends the run for inspection. A
  raise inside `fun` leaves the entry open.

  When the attempt is over (its run is stopping, or another attempt took the step),
  the next journal call does not return: it ends the attempt with a throw. Whatever
  the code does after catching it is discarded.
  """

  @doc """
  Pause until `unix_ms` without holding a worker, like `sleep/3`. The journal
  records the time, so every attempt matches it; the duration is fixed when first
  recorded (a past time sleeps 1 ms; one more than a year away is refused).
  """
  def sleep_until(options, key, unix_ms) when is_integer(unix_ms) do
    pause(
      options,
      %{action: :begin_entry, key: key, kind: :sleep, until_unix_ms: unix_ms},
      fn _ -> :ok end
    )
  end

  @doc """
  Pause the step for `duration_ms` (1 ms to a year) without holding a worker.

  The first time, this records the sleep and ends the attempt (it does not
  return); the engine resumes the step with a new attempt once the sleep is due,
  and on that attempt the call returns `:ok` immediately. Code before it should be
  journaled so the new attempt replays it from the journal.
  """
  def sleep(options, key, duration_ms) do
    pause(
      options,
      %{action: :begin_entry, key: key, kind: :sleep, duration_ms: duration_ms},
      fn _ -> :ok end
    )
  end

  @doc """
  Whether this step runs code patched under `change_id`, to change a journaled
  step's code while runs of it are in flight:

      if Loom.Journal.patched(options, "dedupe-search"),
        do: dedupe_then_search(options),
        else: search(options)

  The first time a step reaches the marker it is `true`, unless an earlier
  attempt of the step went past this point under code without the marker
  (it recorded calls this attempt has not replayed): then it is `false`, so that
  run keeps the old calls and its journal stays consistent. The answer is
  recorded, so every later attempt of the step takes the same branch, and a
  rewind takes the new one. Once no run on the old code remains, delete the old
  branch and keep the call (or remove both).
  """
  def patched(options, change_id) when is_binary(change_id) do
    case Map.get(options, :loom_journal) do
      journal when is_function(journal, 1) ->
        case journal.(%{action: :begin_entry, key: "patch:" <> change_id, kind: :patch}) do
          {:ok, %{state: :completed, result: result}} -> result == true
          error -> raise ArgumentError, "patch marker unavailable: #{inspect(error)}"
        end

      _ ->
        raise ArgumentError, "patched/2 needs a journaled operation"
    end
  end

  @doc """
  Ask a person and wait for the answer, without holding a worker: for an agent
  that must not act on its own, such as before sending money or deleting data.

      case Loom.Journal.ask(options, "refund", %{"action" => "refund", "amount" => 120},
             answer_schema: %{"type" => "object", "required" => ["approved"]}) do
        {:ok, %{"approved" => true}} -> refund()
        {:ok, _} -> :declined
        :timeout -> :escalate
      end

  The question (JSON) is recorded with the step and listed in the run's
  `questions` (`step_id`, `key`, `question`, `answer_schema`, `asked_at_unix_ms`,
  `deadline_unix_ms`) until `Loom.answer/3` answers it; the answer must satisfy
  `answer_schema:` (the input_schema subset of JSON Schema) when one is given.
  The attempt ends at the question, like `wait/4`, and the step resumes with the
  answer on a new attempt; later attempts get the recorded answer back.
  `timeout_ms:` (default 7 days, at most a year) returns `:timeout` when nobody
  answers in time.
  """
  def ask(options, key, question, ask_options \\ []) do
    entry =
      %{
        action: :begin_entry,
        key: key,
        kind: :ask,
        question: question,
        timeout_ms: Keyword.get(ask_options, :timeout_ms, 604_800_000)
      }
      |> then(fn e ->
        case Keyword.get(ask_options, :answer_schema) do
          nil -> e
          schema -> Map.put(e, :answer_schema, schema)
        end
      end)

    pause(options, entry, fn
      %{wait_outcome: :timed_out} -> :timeout
      %{result: value} -> {:ok, value}
    end)
  end

  @doc """
  Create a waitpoint token for this step's signal `signal_name`, to hand to an
  external system or a person (for example as a link). Completing it
  (`Loom.complete_waitpoint/3`, or `POST /v1/waitpoints/:token` on a server)
  delivers that signal without Loom credentials, so keep it secret. Then
  `wait/4` for the same signal name. Returns `{:ok, token}`; later attempts get
  the same token back.
  """
  def create_waitpoint(options, key, signal_name) do
    case Map.get(options, :loom_journal) do
      journal when is_function(journal, 1) ->
        case journal.(%{action: :begin_entry, key: key, kind: :token, signal_name: signal_name}) do
          {:ok, %{state: :completed, result: %{"token" => token}}} -> {:ok, token}
          error -> error
        end

      _ ->
        {:error, %{schema_version: 1, code: :journal_not_enabled}}
    end
  end

  @doc """
  Continue as a new run: start a run of the same definition with `input` (fresh
  deadline, journal and limits, same scope, owner and priority) and complete this
  step with `%{"continued_as" => workflow_id}`. Use it for long agents and sessions
  that would otherwise reach the journal's limits. The successor's identity derives
  from this run and step, so a lost reply or repeated attempt never starts two. It
  does not return on success; a refused submission returns `{:error, result}`.
  If this run is cancelled, fails or is rejected before the step has completed,
  the successor it started is cancelled too; once the step completed, the
  successor carries on by itself.
  """
  def continue_as_new(options, input, key \\ "loom:continue") do
    case Map.get(options, :loom_journal) do
      journal when is_function(journal, 1) ->
        case journal.(%{action: :begin_entry, key: key, kind: :continue, input: input}) do
          {:ok, %{state: :completed, result: %{workflow_id: next}}} ->
            throw({:loom_journal_continue, next})

          {:ok, %{state: :failed, result: result}} ->
            {:error, result}

          error ->
            error
        end

      _ ->
        {:error, %{schema_version: 1, code: :journal_not_enabled}}
    end
  end

  @doc """
  Wait in code for the next event of `type` published in this run's scope whose
  payload matches every condition in `filter` (at most 8, such as
  `%{path: ["amount"], gte: 100}`; build them with `Loom.EventTrigger.filter/3`). Like `wait/4` it ends the attempt until the event
  arrives or `timeout_ms` passes; returns `{:ok, %{"id", "type", "payload"}}` or
  `:timeout`. Only events published after the wait was recorded count; one
  published while the run is suspended is kept until it resumes.
  """
  def wait_for_event(options, key, type, filter, timeout_ms) do
    pause(
      options,
      %{
        action: :begin_entry,
        key: key,
        kind: :event,
        event_type: type,
        filter: filter,
        timeout_ms: timeout_ms
      },
      fn
        %{wait_outcome: :timed_out} -> :timeout
        %{result: value} -> {:ok, value}
      end
    )
  end

  @doc """
  Receive the next message sent to this run (`Loom.send_message/3`), in send order.

  Returns `{:ok, %{"message_id" => id, "sequence" => n, "value" => value,
  "sent_at_unix_ms" => ms}}` at once if a message is queued; otherwise waits up to
  `timeout_ms` without holding a worker (the attempt ends and the step resumes on a
  new one, like `wait/4`) and returns `:timeout` if none arrives. With
  `timeout_ms` 0 it never waits: it returns `:empty` when no message is queued,
  which suits checking for steering input between model turns. The result is
  recorded under `key`, so use a new key for each receive (for example
  `"msg-\#{turn}"`). The first step that receives owns the run's inbox.
  """
  def receive_message(options, key, timeout_ms) do
    pause(
      options,
      %{action: :begin_entry, key: key, kind: :receive, timeout_ms: timeout_ms},
      fn
        %{wait_outcome: :timed_out} -> :timeout
        %{result: :null} -> :empty
        %{result: nil} -> :empty
        %{result: message} -> {:ok, message}
      end
    )
  end

  @doc """
  Wait for a named signal for up to `timeout_ms` without holding a worker.

  Returns `{:ok, value}` with the signal's value or `:timeout`. As with `sleep/3`,
  the first call ends the attempt and the step resumes on a new attempt. Deliver the
  signal with `Loom.signal/3` using this step's ID and `signal_name`.

  `schema:` (the `input_schema` subset, string keys) is checked when the signal is
  delivered: a value that does not satisfy it is refused with
  `:signal_schema_mismatch` and the step keeps waiting.
  """
  def wait(options, key, signal_name, timeout_ms, wait_options \\ []) do
    request = %{
      action: :begin_entry,
      key: key,
      kind: :wait,
      signal_name: signal_name,
      timeout_ms: timeout_ms
    }

    request =
      case Keyword.get(wait_options, :schema) do
        nil -> request
        schema -> Map.put(request, :signal_schema, schema)
      end

    pause(
      options,
      request,
      fn
        %{wait_outcome: :timed_out} -> :timeout
        %{result: value} -> {:ok, value}
      end
    )
  end

  @doc """
  Wait for the first of several things, recorded under `key`: a signal, the
  run's next message or a matching event, or `timeout_ms` passing. `branches`
  maps a name to what it waits for:

      Loom.Journal.wait_any(options, "turn", %{
        "reply" => :message,
        "approved" => {:signal, "approved"},
        "paid" => {:event, "payment.succeeded", [%{path: ["order"], equals: id}]}
      }, 600_000)

  `{:signal, name}` (or `{:signal, name, schema}`), `:message`,
  `{:event, type}` (or `{:event, type, filter}`) and `{:child, spawn_key}` (a child
  this step started with `spawn/5` under that key finishing; its value is
  `%{"status", "workflow_id", "output"}` as `join/3` gives), up to 8, each name and signal
  or event type once; `"timeout"` is reserved. Returns `{:ok, name, value}` for
  the first that came (a message as `receive_message/3` returns it, an event as
  `wait_for_event` does) or `:timeout`. Like `wait/5`, the step pauses without a
  worker and later attempts get the recorded answer.
  """
  def wait_any(options, key, branches, timeout_ms) when is_map(branches) do
    request = %{
      action: :begin_entry,
      key: key,
      kind: :wait_any,
      branches: Enum.map(branches, &branch/1),
      timeout_ms: timeout_ms
    }

    pause(options, request, fn
      %{wait_outcome: :timed_out} -> :timeout
      %{result: %{"name" => name, "value" => value}} -> {:ok, name, value}
    end)
  end

  defp branch({name, :message}), do: %{name: name, message: true}
  defp branch({name, {:signal, signal}}), do: %{name: name, signal: signal}

  defp branch({name, {:signal, signal, schema}}),
    do: %{name: name, signal: signal, schema: schema}

  defp branch({name, {:event, type}}), do: %{name: name, event: type}
  defp branch({name, {:event, type, filter}}), do: %{name: name, event: type, filter: filter}
  defp branch({name, {:child, spawn_key}}), do: %{name: name, child: spawn_key}

  @doc """
  Start a child run of the definition declared as `name` in this step's `spawn`
  option, with JSON `input`. Returns `{:ok, %{workflow_id: id}}` (also on a later
  attempt, without starting a second child) or `{:error, result}` if it was refused.

  The child inherits this run's scope, deadline and budget; at most `max_children`
  may be started per step and runtime children nest at most 8 deep. When this run
  is cancelled, fails or is rejected, its runtime children are cancelled.

  With `detached: true` the run is started as a top-level run of its own that
  outlives this one: it has its own deadline, budget and worker build, is not
  cancelled with this run, cannot be joined (`join_unknown_child`), and reports
  `started_by` (`%{workflow_id, step_id, key}`). It is still declared in `spawn`,
  counts toward `max_children`, inherits this run's scope, actor, priority, tags
  and session, and needs `child_start` (with `detached: true` in the resource) and
  `submit` authority. Use it for follow-up work that must happen even if this run
  is cancelled or fails, such as a cleanup or a notification.
  """
  def spawn(options, key, name, input \\ :null, spawn_options \\ []) do
    entry = %{action: :begin_entry, key: key, kind: :spawn, child: name, input: input}

    entry =
      if Keyword.get(spawn_options, :detached, false),
        do: Map.put(entry, :detached, true),
        else: entry

    case Map.get(options, :loom_journal) do
      journal when is_function(journal, 1) ->
        case journal.(entry) do
          {:ok, %{state: :completed, result: result}} -> {:ok, result}
          {:ok, %{state: :failed, result: result}} -> {:error, result}
          error -> error
        end

      _ ->
        {:error, %{schema_version: 1, code: :journal_not_enabled}}
    end
  end

  @doc """
  Wait for the children started under `spawn_keys` to finish, without holding a
  worker. Returns `{:ok, %{key => %{"status" => s, "workflow_id" => id, "output" => o}}}`.
  If any is still running, the first call ends the attempt (it does not return) and
  the step resumes on a new attempt once all have finished.
  """
  def join(options, key, spawn_keys) do
    pause(options, %{action: :begin_entry, key: key, kind: :join, keys: spawn_keys}, fn
      %{result: results} -> {:ok, results}
    end)
  end

  @doc """
  Run `fun.(item)` (or `fun.(item, %{idempotency_key: key})`) for every item as its
  own journaled call `"key/0"`, `"key/1"`, ..., at most `concurrency:` (1-64, default 8)
  at once, and return `{:ok, results}` in order. Each item is the call's recorded
  input, so a changed list is a journal divergence; completed items are not run
  again on a later attempt. `fun` returns `{:ok, result}` or `{:error, result}` as
  for `step/6`, whose options (`retry:`, `output_schema:`, `cache:`, ...) apply to
  every call. At most 256 items.

  Failures: by default the first `{:error, _}` (by index) is returned once the
  running calls have finished. With `settle: true` it returns `{:ok, outcomes}`, each
  item's `{:ok, result}` or `{:error, result}`. With `fail_fast: true` no new call
  starts after a failure; running calls finish and are recorded, and items never
  started are `:skipped` (which ones depends on timing). A call that ends the
  attempt (a pause) ends it first; an exception is re-raised.
  """
  def map(options, key, effect, items, fun, opts \\ [])
      when (is_function(fun, 1) or is_function(fun, 2)) and is_list(opts) do
    items = Enum.to_list(items)
    if length(items) > 256, do: raise(ArgumentError, "map takes at most 256 items")
    {concurrency, opts} = Keyword.pop(opts, :concurrency, 8)
    {settle, opts} = Keyword.pop(opts, :settle, false)
    {fail_fast, step_opts} = Keyword.pop(opts, :fail_fast, false)

    calls =
      for {item, index} <- Enum.with_index(items) do
        body =
          if is_function(fun, 2),
            do: fn info -> fun.(item, info) end,
            else: fn -> fun.(item) end

        fn -> step(options, "#{key}/#{index}", effect, item, body, step_opts) end
      end

    {:ok, replies} = concurrently(calls, concurrency, fail_fast)
    outcomes(replies, settle)
  end

  defp outcomes(replies, true), do: {:ok, replies}

  defp outcomes(replies, false) do
    case Enum.find(replies, &(not match?({:ok, _}, &1))) do
      nil -> {:ok, Enum.map(replies, fn {:ok, value} -> value end)}
      failure -> failure
    end
  end

  @doc """
  Run different journaled calls at once, `%{key => fun}`, at most `concurrency:`
  (default 8) at a time; returns `{:ok, %{key => result}}`, or the first failure as
  for `map/6`. `opts` are `step/6` options plus `concurrency:`, `settle:` (then
  `{:ok, %{key => outcome}}`) and `fail_fast:`, as for `map/6`.
  """
  def parallel(options, effect, calls, opts \\ []) when is_map(calls) and is_list(opts) do
    {concurrency, opts} = Keyword.pop(opts, :concurrency, 8)
    {settle, opts} = Keyword.pop(opts, :settle, false)
    {fail_fast, step_opts} = Keyword.pop(opts, :fail_fast, false)
    keys = calls |> Map.keys() |> Enum.sort()

    thunks =
      for k <- keys,
          do: fn -> step(options, k, effect, :null, Map.fetch!(calls, k), step_opts) end

    {:ok, replies} = concurrently(thunks, concurrency, fail_fast)

    case outcomes(replies, settle) do
      {:ok, values} -> {:ok, Map.new(Enum.zip(keys, values))}
      failure -> failure
    end
  end

  @doc """
  Start one child run of the declared definition `name` per input (spawn keys
  `"key/0"`, ...) and wait for them all. Returns `{:ok, children}` in input order,
  each `%{"status", "workflow_id", "output"}`, or the first refused spawn's
  `{:error, result}`. At most 64 children (and the step's `spawn.max_children`).
  """
  def fan_out(options, key, name, inputs) do
    inputs = Enum.to_list(inputs)
    if length(inputs) not in 1..64, do: raise(ArgumentError, "fan_out takes 1 to 64 inputs")
    keys = for i <- 0..(length(inputs) - 1), do: "#{key}/#{i}"

    spawned =
      Enum.reduce_while(Enum.zip(keys, inputs), :ok, fn {k, input}, :ok ->
        case spawn(options, k, name, input) do
          {:ok, _} -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)

    with :ok <- spawned, {:ok, joined} <- join(options, "#{key}/join", keys) do
      {:ok, Enum.map(keys, &Map.fetch!(joined, &1))}
    end
  end

  # Runs the thunks at most `concurrency` at a time, in order. A throw (a journal
  # pause ends the attempt) or an exception is re-raised here, a pause first.
  defp concurrently(thunks, concurrency, fail_fast) when concurrency in 1..64 do
    failed = :atomics.new(1, [])

    outcomes =
      thunks
      |> Task.async_stream(
        fn thunk ->
          if fail_fast and :atomics.get(failed, 1) == 1 do
            {:returned, :skipped}
          else
            try do
              case thunk.() do
                {:ok, _} = ok ->
                  {:returned, ok}

                other ->
                  :atomics.put(failed, 1, 1)
                  {:returned, other}
              end
            catch
              kind, reason ->
                :atomics.put(failed, 1, 1)
                {:raised, kind, reason, __STACKTRACE__}
            end
          end
        end,
        max_concurrency: concurrency,
        ordered: true,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, outcome} -> outcome end)

    raised = for {:raised, _, _, _} = r <- outcomes, do: r

    case Enum.find(raised, &match?({:raised, :throw, {:loom_journal_yield, _}, _}, &1)) ||
           List.first(raised) do
      nil -> {:ok, for({:returned, value} <- outcomes, do: value)}
      {:raised, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
    end
  end

  defp concurrently(_, _, _), do: raise(ArgumentError, "concurrency is 1 to 64")

  @doc """
  Answer the request that resumed the wait recorded under `key`
  (`Loom.send_request/3` delivers a request as that wait's signal). The caller receives
  `value` as the response. A later attempt may repeat the same response.
  """
  def respond(options, key, value) do
    case Map.get(options, :loom_journal) do
      journal when is_function(journal, 1) ->
        case journal.(%{action: :begin_entry, key: key, kind: :respond, input: value}) do
          {:ok, _} -> :ok
          error -> error
        end

      _ ->
        {:error, %{schema_version: 1, code: :journal_not_enabled}}
    end
  end

  @doc """
  Take `units` from the instance's shared rate limiter `limiter` before a call
  (see "Shared rate limits" in the README). Options: `units:` (default 1), `key:`
  (a string selecting the limiter's bucket, such as a user or API key; default the
  shared bucket) and `wait_ms:` (0–60,000, default 10,000): how long to wait in this
  process for the units. A longer wait ends the attempt like `sleep/3`, and the
  step resumes and asks again once the units will have refilled.

  Returns `{:ok, %{"units" => units, "remaining" => available}}`. A later attempt
  of the step gets the recorded grant back without taking units again, so put the
  call it guards in a journaled `step/5` after it. In-process waits use real time.
  """
  def rate_limit(options, key, limiter, opts \\ []) do
    request = %{
      action: :begin_entry,
      key: key,
      kind: :rate_limit,
      limiter: limiter,
      units: Keyword.get(opts, :units, 1),
      limit_key: Keyword.get(opts, :key, :null),
      wait_ms: Keyword.get(opts, :wait_ms, 10_000)
    }

    request =
      if request.limit_key in [nil, :null], do: Map.delete(request, :limit_key), else: request

    acquire(options, request, System.monotonic_time(:millisecond) + request.wait_ms)
  end

  defp acquire(options, request, until) do
    case Map.get(options, :loom_journal) do
      journal when is_function(journal, 1) ->
        case journal.(request) do
          {:ok, %{state: :completed, result: result}} ->
            {:ok, result}

          {:ok, %{state: :retry, retry_after_ms: ms}} ->
            left = until - System.monotonic_time(:millisecond)
            Process.sleep(min(ms, max(left, 0)))
            acquire(options, %{request | wait_ms: max(left - ms, 0)}, until)

          {:ok, %{state: :yield}} ->
            throw({:loom_journal_yield, request.key})

          error ->
            error
        end

      _ ->
        {:error, %{schema_version: 1, code: :journal_not_enabled}}
    end
  end

  @doc """
  Score this run, recorded under `key` so later attempts do not score it again:
  `name` (such as `"helpfulness"`), a number `value` and an optional `comment:`.
  Counts like `Loom.score_run/3`. Returns `{:ok, %{"recorded" => true}}`.
  """
  def score(options, key, name, value, opts \\ []) when is_number(value) do
    request = %{key: key, kind: :score, name: name, value: value}

    memory(
      options,
      case Keyword.fetch(opts, :comment) do
        {:ok, comment} -> Map.put(request, :comment, comment)
        :error -> request
      end
    )
  end

  @doc """
  Read `key` of the durable memory `store` in the run's scope, recorded under the
  journal key `entry`: later attempts get the same answer. Returns
  `{:ok, %{"value" => v, "revision" => r}}` (`revision` 0: absent). See
  `Loom.get_memory/4` for reading it from outside a run.
  """
  def get_memory(options, entry, store, key),
    do: memory(options, %{key: entry, kind: :memory_get, store: store, memory_key: key})

  @doc """
  Write `value` (JSON, at most 64 KiB) to `key` of the durable memory `store`,
  once: a later attempt gets the recorded result instead of writing again. With
  `expected_revision:` (0: the key must not exist) a mismatch is not an error but
  `{:ok, %{"written" => false, "revision" => current}}`; otherwise
  `{:ok, %{"written" => true, "revision" => new}}`. `ttl_ms:` lets the key expire.
  """
  def put_memory(options, entry, store, key, value, opts \\ []),
    do:
      memory(
        options,
        %{key: entry, kind: :memory_put, store: store, memory_key: key, value: value || :null}
        |> expected(opts)
      )

  @doc "Delete `key` of the durable memory `store`, once. Returns `{:ok, %{\"deleted\" => bool, \"revision\" => r}}`."
  def delete_memory(options, entry, store, key, opts \\ []),
    do:
      memory(
        options,
        %{key: entry, kind: :memory_delete, store: store, memory_key: key} |> expected(opts)
      )

  @doc """
  Read-modify-write `key` of the durable memory `store`: `fun` gets the current
  value (`nil` when absent) and returns the new one, which is written only if
  nothing else wrote the key in between; otherwise it reads again and calls `fun`
  again, up to `max_tries:` (10). Entries are recorded under `entry` plus
  `:get:<n>` and `:put:<n>`, so `fun` must be deterministic.
  Returns `{:ok, %{"value" => new, "revision" => r}}` or
  `{:error, %{code: :memory_update_conflict}}`.
  """
  def update_memory(options, entry, store, key, fun, opts \\ []) when is_function(fun, 1),
    do: update_memory(options, entry, store, key, fun, Keyword.get(opts, :max_tries, 10), 0)

  defp update_memory(_, _, _, _, _, max, n) when n >= max,
    do: {:error, %{schema_version: 1, code: :memory_update_conflict}}

  defp update_memory(options, entry, store, key, fun, max, n) do
    with {:ok, %{"value" => value, "revision" => revision}} <-
           get_memory(options, "#{entry}:get:#{n}", store, key),
         new = fun.(if(value == :null, do: nil, else: value)),
         {:ok, %{"written" => written, "revision" => r}} <-
           put_memory(options, "#{entry}:put:#{n}", store, key, new, expected_revision: revision) do
      if written,
        do: {:ok, %{"value" => new, "revision" => r}},
        else: update_memory(options, entry, store, key, fun, max, n + 1)
    end
  end

  defp expected(request, opts),
    do: Map.merge(request, Map.new(Keyword.take(opts, [:expected_revision, :ttl_ms])))

  @doc """
  List keys of the durable memory `store`, recorded under the journal key
  `entry`: those starting with `prefix:`, after the `after:` cursor, at most
  `limit:` (20, up to 100), with values within the journal's 64 KiB. Returns
  `{:ok, %{"entries" => [%{"key", "value", "revision", ...}], "next" => cursor | nil}}`.
  A value too large for a page is `:null`, and its entry has `"value_omitted" => true`:
  read it with `get_memory/4`.
  """
  def list_memory(options, entry, store, opts \\ []) do
    request =
      Map.merge(
        %{key: entry, kind: :memory_list, store: store},
        Map.new(Keyword.take(opts, [:prefix, :after, :limit]))
      )

    with {:ok, %{"next" => next} = page} <- memory(options, request),
         do: {:ok, %{page | "next" => if(next == :null, do: nil, else: next)}}
  end

  defp memory(options, request) do
    case Map.get(options, :loom_journal) do
      journal when is_function(journal, 1) ->
        case journal.(Map.put(request, :action, :begin_entry)) do
          {:ok, %{state: :completed, result: result}} -> {:ok, result}
          {:ok, other} -> {:error, %{schema_version: 1, code: :unexpected_reply, reply: other}}
          error -> error
        end

      _ ->
        {:error, %{schema_version: 1, code: :journal_not_enabled}}
    end
  end

  @doc """
  Correct the rate-limit acquisition recorded under `acquired_key` by the units
  actually used (for example a model call's total tokens after estimating them
  first): the difference is refunded to its bucket or charged, once. Recorded under
  `key`, so a later attempt does not settle again. Returns `{:ok, %{"delta" => d}}`.
  """
  def settle_rate_limit(options, key, acquired_key, used_units) do
    case Map.get(options, :loom_journal) do
      journal when is_function(journal, 1) ->
        case journal.(%{
               action: :begin_entry,
               key: key,
               kind: :rate_limit_settle,
               acquired_key: acquired_key,
               units: used_units
             }) do
          {:ok, %{state: :completed, result: result}} -> {:ok, result}
          error -> error
        end

      _ ->
        {:error, %{schema_version: 1, code: :journal_not_enabled}}
    end
  end

  defp pause(options, request, completed) do
    case Map.get(options, :loom_journal) do
      journal when is_function(journal, 1) ->
        case journal.(request) do
          {:ok, %{state: :completed} = reply} -> completed.(reply)
          # Ends this attempt; the engine records it as yielded.
          {:ok, %{state: :yield}} -> throw({:loom_journal_yield, request.key})
          error -> error
        end

      _ ->
        {:error, %{schema_version: 1, code: :journal_not_enabled}}
    end
  end

  @doc """
  Run or reuse one journaled sub-step. See the module documentation.

  `fun` takes no arguments, or one: `%{idempotency_key: key}`, a value that is the
  same for every attempt of this entry. Pass it to APIs that deduplicate requests,
  so a call repeated after a lost worker has no second effect.
  """
  def step(options, key, effect, input \\ :null, fun)
      when is_function(fun, 0) or is_function(fun, 1),
      do: step(options, key, effect, input, fun, [])

  @doc """
  `step/5` with options. `reconcile:` settles an `:uncertain_mutation` call that a
  lost attempt left open (unless the operation registered
  `recovery: %{uncertain: :suspend}`). It receives `%{idempotency_key: key}` and
  returns `{:completed, result}` or `{:failed, result}` (recorded without running
  `fun`), `:not_started` (the effect did not happen: `fun` runs now), or anything
  else when it cannot tell. Without an answer, by default (`on_unresolved:
  :surface`), the call is recorded as uncertain and `step` returns
  `{:error, %{"reason" => "outcome_unknown", "idempotency_key" => key}}`, now and on
  every later attempt: Loom never repeats it on its own, and the code decides. With
  `on_unresolved: :suspend` or `:fail`, the attempt ends `:uncertain` with reason
  `unresolved_effect` and the run suspends or the step fails.

  `cache: %{ttl_ms: ms}` (1 s to 30 days; optional `name:`) reuses a result that
  any run in the same scope recorded for the same input within `ms`, without
  running `fun`: for `:read_only` and `:billable` calls, such as model calls with
  identical prompts. A completed result is stored for later runs. Calls share a
  cache by operation (or by `name:`); `Loom.clear_step_cache/3` empties one.

  `circuit_breaker: name` guards the call with the instance's circuit breaker
  (`circuit_breakers:` instance option): while it is open the call does not run.
  This process waits up to `wait_ms:` (0–60,000, default 10,000) for it to let the
  call through; a longer wait ends the attempt like `sleep/3`, and the step
  resumes and asks again. A raised exception while the call runs counts as a
  failure of the dependency; a returned `{:error, _}` is the code's own decision
  and does not.

  `compensate: %{operation: name, operation_version: version, input: value}`
  registers this call's undo (a saga step): if the run ends failed, cancelled or
  rejected after the call completed, or with its outcome uncertain, a
  compensation run calls that operation, newest undo first. Its step input is
  `%{"workflow_id", "step_id", "call" => key, "status", "input" => value,
  "output" => this call's result, "run_input"}` (see `Loom.Workflow.operation/5`).

  `output_schema: schema` (the `input_schema` subset of JSON Schema, string keys)
  checks a completed result when it is recorded. One that does not satisfy it is
  recorded as the call's failure instead and `step` returns `{:error, %{"reason"
  => "output_schema_mismatch", "path" => path, "error" => reason, "output" =>
  result}}`, for example to ask a model again under another key. A later attempt
  of the step runs the call again rather than replaying the refusal.

  `retry: %{max_attempts: n, initial_delay_ms: 1000, backoff_factor: 2,
  max_delay_ms: 60_000}` gives the call its own retries: when `fun` raises,
  Loom lets it run again up to `n` tries in all, waiting `initial_delay_ms` and
  then `backoff_factor` times longer each time (at most `max_delay_ms`).
  Waits up to `wait_ms:` (default 10,000) happen in this process; longer ones end
  the attempt like `sleep/3` and the step resumes for the next try. The step's
  other calls are not repeated and its attempts are not used up. When no tries
  are left the call is recorded failed and `step` returns `{:error, %{"reason" =>
  "retries_exhausted", "tries" => n, "error" => %{"type", "message"}}}`. A returned
  `{:error, _}` is the code's decision and is not retried. Not for
  `:uncertain_mutation` calls. To respect a provider's "try again in N seconds",
  raise `Loom.Journal.RetryAfter` (or any exception with an integer
  `retry_after_ms` field): the wait is then never shorter than that.
  """
  def step(options, key, effect, input, fun, opts)
      when (is_function(fun, 0) or is_function(fun, 1)) and is_list(opts) do
    case Map.get(options, :loom_journal) do
      journal when is_function(journal, 1) ->
        request = %{action: :begin_entry, key: key, effect: effect, input: input}

        request =
          if opts[:cache], do: Map.put(request, :cache, Map.new(opts[:cache])), else: request

        request =
          if opts[:output_schema],
            do: Map.put(request, :output_schema, opts[:output_schema]),
            else: request

        request =
          if opts[:compensate],
            do: Map.put(request, :compensate, Map.new(opts[:compensate])),
            else: request

        request =
          if opts[:retry],
            do:
              Map.merge(request, %{
                retry: Map.new(opts[:retry]),
                wait_ms: Keyword.get(opts, :wait_ms, 10_000)
              }),
            else: request

        request =
          case opts[:circuit_breaker] do
            nil ->
              request

            name ->
              Map.merge(request, %{
                circuit_breaker: name,
                wait_ms: Keyword.get(opts, :wait_ms, 10_000)
              })
          end

        case guarded(journal, request) do
          # The run is paused (Loom.pause/3): the call does not run, the attempt ends.
          {:ok, %{state: :yield}} ->
            throw({:loom_journal_yield, key})

          {:ok, %{state: :completed, result: result}} ->
            {:ok, result}

          {:ok, %{state: :failed, result: result}} ->
            {:error, result}

          {:ok, %{state: :uncertain, result: result}} ->
            {:error, result}

          # A call between tries whose backoff has not passed yet.
          {:ok, %{state: :retry, retry_after_ms: ms}} ->
            Process.sleep(ms)
            step(options, key, effect, input, fun, opts)

          {:ok, %{state: :new} = reply} ->
            if opts[:retry],
              do: retried(journal, options, key, effect, input, fun, opts, reply),
              else: run(journal, key, fun, reply)

          {:ok, %{state: :unknown} = reply} ->
            settle(journal, key, fun, reply, opts[:reconcile])

          error ->
            error
        end

      _ ->
        {:error, %{schema_version: 1, code: :journal_not_enabled}}
    end
  end

  # An open circuit breaker answers `retry` (wait here, then ask again within
  # `wait_ms`) or `yield` (end the attempt; the step resumes and asks again).
  defp guarded(journal, %{circuit_breaker: _} = request),
    do: guarded(journal, request, System.monotonic_time(:millisecond) + request.wait_ms)

  defp guarded(journal, request), do: journal.(request)

  defp guarded(journal, request, until) do
    case journal.(request) do
      {:ok, %{state: :retry, retry_after_ms: ms}} ->
        left = until - System.monotonic_time(:millisecond)
        Process.sleep(min(ms, max(left, 0)))
        guarded(journal, %{request | wait_ms: max(left - ms, 0)}, until)

      {:ok, %{state: :yield}} ->
        throw({:loom_journal_yield, request.key})

      reply ->
        reply
    end
  end

  defp settle(journal, key, fun, reply, reconcile) when is_function(reconcile, 1) do
    case reconcile.(%{idempotency_key: Map.get(reply, :idempotency_key)}) do
      {:completed, result} -> record(journal, key, :completed, result)
      {:failed, result} -> record(journal, key, :failed, result)
      :not_started -> run(journal, key, fun, reply)
      _ -> unresolved(journal, key, reply)
    end
  end

  defp settle(journal, key, _, reply, _), do: unresolved(journal, key, reply)

  # With `on_unresolved: :surface` (the default) the call is recorded as uncertain
  # and returned to the code, now and on every later attempt, as
  # `{:error, %{"reason" => "outcome_unknown", "idempotency_key" => key}}`.
  defp unresolved(journal, key, %{on_unresolved: :surface} = reply) do
    unknown = %{
      "reason" => "outcome_unknown",
      "idempotency_key" => Map.get(reply, :idempotency_key)
    }

    case journal.(%{action: :commit, key: key, outcome: :uncertain, result: unknown}) do
      {:ok, _} -> {:error, unknown}
      error -> error
    end
  end

  defp unresolved(_, key, _), do: throw({:loom_journal_unresolved, key})

  defp record(journal, key, outcome, result) do
    committed(
      journal.(%{action: :commit, key: key, outcome: outcome, result: result}),
      outcome,
      result
    )
  end

  # A completed result its output_schema refused is recorded, and returned, as a failure.
  # Otherwise the result is returned as Loom recorded it, which is what a later
  # attempt reads back.
  defp committed({:ok, %{state: :failed, result: refused}}, :completed, _), do: {:error, refused}
  defp committed({:ok, reply}, :completed, result), do: {:ok, Map.get(reply, :result, result)}
  defp committed({:ok, reply}, _, result), do: {:error, Map.get(reply, :result, result)}
  defp committed(error, _, _), do: error

  # A call with its own retry policy: a raised exception is reported, and Loom
  # answers when it runs again (here after a short wait, or on a resumed attempt)
  # or that no tries are left.
  defp retried(journal, options, key, effect, input, fun, opts, reply) do
    run(journal, key, fun, reply)
  rescue
    exception ->
      error = %{
        "type" => inspect(exception.__struct__),
        "message" => String.slice(Exception.message(exception), 0, 2000)
      }

      commit = %{action: :commit, key: key, outcome: :retry, result: error}

      commit =
        case exception do
          %{retry_after_ms: ms} when is_integer(ms) and ms > 0 ->
            Map.put(commit, :retry_after_ms, min(ms, 86_400_000))

          _ ->
            commit
        end

      case journal.(commit) do
        {:ok, %{state: :retry, retry_after_ms: ms}} ->
          Process.sleep(ms)
          step(options, key, effect, input, fun, opts)

        {:ok, %{state: :yield}} ->
          throw({:loom_journal_yield, key})

        {:ok, %{state: :failed, result: result}} ->
          {:error, result}

        other ->
          other
      end
  end

  defp run(journal, key, fun, reply) do
    value =
      if is_function(fun, 1),
        do: fun.(%{idempotency_key: Map.get(reply, :idempotency_key)}),
        else: fun.()

    {outcome, result} =
      case value do
        {:ok, result} -> {:completed, result}
        {:error, result} -> {:failed, result}
      end

    committed(
      journal.(%{action: :commit, key: key, outcome: outcome, result: result}),
      outcome,
      result
    )
  end
end
