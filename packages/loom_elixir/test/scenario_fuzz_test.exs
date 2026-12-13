# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomScenarioFuzzTest do
  # Randomized scenarios: random workflows driven by random interleavings of
  # operator actions, signals, gate decisions and injected faults (and restarts
  # on PostgreSQL). After every action the invariants every run must keep are
  # checked; at the end every run is driven to a finish. A failure prints its
  # seed: LOOM_FUZZ_SEED=<seed> replays exactly that scenario, LOOM_FUZZ_RUNS=<n>
  # sets how many seeds run, LOOM_FUZZ_ACTIONS=<n> how many actions each takes,
  # LOOM_FUZZ_FLOW=<strategy> (cancel_in_progress, ...) fixes the flow control.
  use ExUnit.Case, async: false

  @moduletag timeout: :infinity

  # A well-behaved client: a read refused with `unavailable` (a saturated pool
  # sheds public calls; see docs/configuration.md) is retried with backoff. A
  # read still refused after 30 s fails the scenario: the engine starved it.
  defmodule Reads do
    def get(i, c, id), do: retry(fn -> Loom.get(i, c, id) end)
    def events(i, c, id, options), do: retry(fn -> Loom.events(i, c, id, options) end)
    def list(i, c, options), do: retry(fn -> Loom.list(i, c, options) end)
    def schedule(i, c, id), do: retry(fn -> Loom.schedule(i, c, id) end)

    def schedule_history(i, c, id, options \\ []),
      do: retry(fn -> Loom.schedule_history(i, c, id, options) end)

    def definition_pause(i, c, name), do: retry(fn -> Loom.definition_pause(i, c, name) end)
    def pending(i, c, query), do: retry(fn -> Loom.Workers.pending(i, c, query) end)
    def circuit_breakers(i, c), do: retry(fn -> Loom.circuit_breakers(i, c) end)
    def rate_limits(i, c), do: retry(fn -> Loom.rate_limits(i, c) end)
    def worker_build(i, c), do: retry(fn -> Loom.worker_build(i, c) end)
    def stream(i, c, id, options), do: retry(fn -> Loom.stream(i, c, id, options) end)
    def discover(i, c, query), do: retry(fn -> Loom.Workers.discover(i, c, query) end)
    def read(fun), do: retry(fun)

    defp retry(read, deadline \\ nil, backoff \\ 20) do
      deadline = deadline || System.monotonic_time(:millisecond) + 30_000

      case read.() do
        {:error, %{code: :unavailable}} = shed ->
          if System.monotonic_time(:millisecond) > deadline do
            shed
          else
            Process.sleep(backoff + :rand.uniform(backoff))
            retry(read, deadline, min(backoff * 2, 500))
          end

        other ->
          other
      end
    end
  end

  # Records the input a triggered run was started with (the event, or the batch).
  defmodule Record do
    @behaviour Loom.Operation
    def execute(envelope, %{ledger: ledger}) do
      :ets.insert(ledger, {{:event_run, envelope.workflow_id}, envelope.input["workflow"]})
      Loom.Operation.result(envelope, :completed, %{}, receipt_ref: "r")
    end
  end

  # An on_failure handler: records the failure it was told about.
  defmodule Handle do
    @behaviour Loom.Operation
    def execute(envelope, %{ledger: ledger}) do
      failed = envelope.input["workflow"]["failed_run"]
      :ets.insert(ledger, {{:handled, failed["workflow_id"], envelope.workflow_id}, failed})
      Loom.Operation.result(envelope, :completed, %{}, receipt_ref: "r")
    end
  end

  # What step code saw that it must never see, for the tester to report.
  defmodule Violation do
    def record(ledger, envelope, what),
      do: :ets.insert(ledger, {{:violation, envelope.attempt_id}, envelope.workflow_id, what})
  end

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # A plain embedded step. Counts each execution of each attempt, and fails
  # retryably on its first `fail` executions in a run.
  defmodule Work do
    @behaviour Loom.Operation
    def execute(envelope, %{ledger: ledger} = options) do
      :ets.update_counter(ledger, {:attempt, envelope.attempt_id}, 1, {nil, 0})
      name = envelope.input["step"]["name"]
      emit(envelope, name, options)
      runs = :ets.update_counter(ledger, {:step, envelope.workflow_id, name}, 1, {nil, 0})

      outcome = if runs <= (envelope.input["step"]["fail"] || 0), do: :failed, else: :completed
      :ets.insert(ledger, {{:result, envelope.attempt_id}, outcome, name})
      report(envelope, outcome, name)
    end

    # Reports what the attempt really did, from the ledger: an injected
    # :uncertain outcome hides it from Loom, not from the provider. An attempt
    # ended before it did anything cost nothing; without that evidence Loom
    # rightly keeps its budget reservation.
    def inspect(envelope, %{ledger: ledger}) do
      case :ets.lookup(ledger, {:result, envelope.attempt_id}) do
        [{_, :completed, name}] -> report(envelope, :completed, name)
        [{_, :failed, _}] -> repeatable(envelope, 1)
        [] -> repeatable(envelope, 0)
      end
    end

    defp repeatable(envelope, used),
      do:
        Loom.Operation.result(envelope, :safely_retryable, %{},
          receipt_ref: "r",
          usage_microunits: used
        )

    # Progress on the run's output stream. The ledger keeps every try (an entry
    # committed just before a restart has no record of its sequence) and what
    # was appended, to compare with what readers see.
    defp emit(envelope, name, %{ledger: ledger} = options) do
      :ets.insert(ledger, {{:emitting, envelope.attempt_id}})
      data = %{"attempt" => envelope.attempt_id, "step" => name}

      case Loom.Stream.emit(options, "work", data) do
        {:ok, %{sequence: seq}} ->
          :ets.insert(ledger, {{:emitted, envelope.workflow_id, seq}, envelope.attempt_id})

        {:error, %{code: code}} ->
          :ets.insert(ledger, {{:emit_refused, envelope.attempt_id}, code})
      end
    end

    defp report(envelope, :failed, _),
      do:
        Loom.Operation.result(envelope, :failed, %{"reason" => "flaky"},
          retryable: true,
          receipt_ref: "r",
          usage_microunits: 1
        )

    defp report(envelope, :completed, name),
      do:
        Loom.Operation.result(envelope, :completed, %{"done" => name},
          receipt_ref: "r",
          usage_microunits: 1
        )
  end

  # A step run by a remote worker: the tester's `worker` action claims, starts
  # and completes its attempts. It never runs here. Inspection reports what the
  # worker recorded, and an attempt it never finished as safe to retry: the
  # worker has no effects of its own.
  defmodule Remote do
    @behaviour Loom.Operation
    def execute(_, _), do: raise("a remote step ran in the instance")

    def inspect(envelope, %{ledger: ledger}) do
      case :ets.lookup(ledger, {:remote, envelope.attempt_id}) do
        [{_, :completed, output}] ->
          Loom.Operation.result(envelope, :completed, output, receipt_ref: "w")

        _ ->
          Loom.Operation.result(envelope, :safely_retryable, %{}, receipt_ref: "w")
      end
    end
  end

  # A journaled step making `calls` charges through a provider that deduplicates
  # on the idempotency key, as a payment API does. Its output lists each charge,
  # so the result Loom recorded can be compared with what the provider holds.
  defmodule Charge do
    @behaviour Loom.Operation
    def execute(envelope, %{ledger: ledger} = options) do
      unless options[:replay],
        do: :ets.update_counter(ledger, {:attempt, envelope.attempt_id}, 1, {nil, 0})

      calls = envelope.input["step"]["calls"] || 1

      guard =
        if envelope.input["step"]["breaker"], do: [circuit_breaker: "fuzz-dep"], else: []

      charges =
        for n <- 1..calls do
          if envelope.input["step"]["rate"],
            do:
              {:ok, %{"units" => 1}} =
                Loom.Journal.rate_limit(options, "rate-#{n}", "fuzz-rate", wait_ms: 300)

          {:ok, charge} =
            Loom.Journal.step(
              options,
              "charge-#{n}",
              :idempotent_mutation,
              %{"n" => n},
              fn %{idempotency_key: key} ->
                id = "ch-#{System.unique_integer([:positive])}"
                :ets.insert_new(ledger, {{:provider, key}, id})
                [{_, held}] = :ets.lookup(ledger, {:provider, key})
                {:ok, %{"key" => key, "id" => held}}
              end,
              if(envelope.input["step"]["undo"],
                do: [compensate: %{operation: "undo", operation_version: "1"}],
                else: []
              ) ++ guard
            )

          charge
        end

      # The units each call really used: the difference to the one taken is
      # refunded or charged once, and a later attempt gets the same answer.
      settled =
        for n <- 1..calls,
            envelope.input["step"]["rate"],
            used = envelope.input["step"]["settle"],
            is_integer(used) do
          case Loom.Journal.settle_rate_limit(options, "settle-#{n}", "rate-#{n}", used) do
            {:ok, %{"delta" => delta}} when delta == used - 1 ->
              delta

            other ->
              Violation.record(
                ledger,
                envelope,
                "settling rate-#{n} at #{used} gave #{inspect(other)}"
              )
          end
        end

      unless options[:replay], do: :ets.insert(ledger, {{:result, envelope.attempt_id}, charges})

      Loom.Operation.result(envelope, :completed, %{"charges" => charges, "settled" => settled},
        receipt_ref: "r"
      )
    end

    # The provider deduplicates, so a retry is safe whatever happened.
    def inspect(envelope, %{ledger: ledger}) do
      case :ets.lookup(ledger, {:result, envelope.attempt_id}) do
        [{_, charges}] ->
          Loom.Operation.result(envelope, :completed, %{"charges" => charges}, receipt_ref: "r")

        [] ->
          Loom.Operation.result(envelope, :safely_retryable, %{}, receipt_ref: "r")
      end
    end
  end

  # A read-only lookup, cacheable across runs: its output is a function of its
  # input alone, so a cached result for another input is visible as a wrong key.
  defmodule Lookup do
    @behaviour Loom.Operation
    def execute(envelope, %{ledger: ledger}) do
      :ets.update_counter(ledger, {:attempt, envelope.attempt_id}, 1, {nil, 0})
      key = envelope.input["step"]["key"]
      output = %{"key" => key, "items" => Enum.map(1..key, &"item-#{&1}")}
      :ets.insert(ledger, {{:result, envelope.attempt_id}, output})
      Loom.Operation.result(envelope, :completed, output, receipt_ref: "r")
    end

    def inspect(envelope, %{ledger: ledger}) do
      case :ets.lookup(ledger, {:result, envelope.attempt_id}) do
        [{_, output}] -> Loom.Operation.result(envelope, :completed, output, receipt_ref: "r")
        [] -> Loom.Operation.result(envelope, :safely_retryable, %{}, receipt_ref: "r")
      end
    end
  end

  # A saga undo. Records each undo it performs, to check what was undone.
  defmodule Undo do
    @behaviour Loom.Operation
    def execute(envelope, %{ledger: ledger}) do
      :ets.update_counter(ledger, {:attempt, envelope.attempt_id}, 1, {nil, 0})
      undo = envelope.input["step"]
      :ets.insert(ledger, {{:undo, envelope.attempt_id}, undo})
      :ets.insert(ledger, {{:result, envelope.attempt_id}, :completed, "undo"})

      Loom.Operation.result(envelope, :completed, %{"undone" => undo["step_id"]},
        receipt_ref: "r"
      )
    end

    def inspect(envelope, %{ledger: ledger}) do
      case :ets.lookup(ledger, {:result, envelope.attempt_id}) do
        [_] -> Loom.Operation.result(envelope, :completed, %{}, receipt_ref: "r")
        [] -> Loom.Operation.result(envelope, :safely_retryable, %{}, receipt_ref: "r")
      end
    end
  end

  # A journaled session that continues as a new run until it has had `turns`
  # turns, as a long agent does to start over with a fresh journal.
  defmodule Session do
    @behaviour Loom.Operation
    def execute(envelope, %{ledger: ledger} = options) do
      unless options[:replay],
        do: :ets.update_counter(ledger, {:attempt, envelope.attempt_id}, 1, {nil, 0})

      turn = envelope.input["workflow"]["turn"] || 1

      {:ok, _} =
        Loom.Journal.step(options, "turn", :read_only, fn -> {:ok, %{"turn" => turn}} end)

      if turn < envelope.input["step"]["turns"] do
        Loom.Journal.continue_as_new(options, %{"turn" => turn + 1})
      else
        unless options[:replay],
          do: :ets.insert(ledger, {{:result, envelope.attempt_id}, :completed, "session"})

        Loom.Operation.result(envelope, :completed, %{"final" => turn}, receipt_ref: "r")
      end
    end

    def inspect(envelope, _),
      do: Loom.Operation.result(envelope, :safely_retryable, %{}, receipt_ref: "r")
  end

  # A journaled agent running a random plan of journal calls, as an AI agent
  # turn does: wait for the first of a signal or a message, ask a person, bump
  # a shared memory counter, leave a note in memory, score its own run, check a
  # patch marker, and look at its inbox without waiting. Each op is recorded
  # under its own key, so its output reports what every op returned.
  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, %{ledger: ledger} = options) do
      unless options[:replay],
        do: :ets.update_counter(ledger, {:attempt, envelope.attempt_id}, 1, {nil, 0})

      plan = envelope.input["step"]["plan"]
      name = envelope.input["step"]["name"]

      results =
        plan
        |> Enum.with_index(1)
        |> Enum.map(fn {op, n} -> op(op, "op-#{n}", name, envelope, options) end)

      Loom.Operation.result(envelope, :completed, %{"plan" => results}, receipt_ref: "r")
    end

    def inspect(envelope, _),
      do: Loom.Operation.result(envelope, :safely_retryable, %{}, receipt_ref: "r")

    defp op(%{"op" => "wait"} = op, key, _, _, options) do
      branches = %{"go" => {:signal, "go"}, "msg" => :message}

      case Loom.Journal.wait_any(options, key, branches, op["timeout_ms"]) do
        {:ok, "msg", message} ->
          %{
            "op" => "wait",
            "got" => "msg",
            "message_id" => message["message_id"],
            "value" => message["value"]
          }

        {:ok, got, _} ->
          %{"op" => "wait", "got" => got}

        :timeout ->
          %{"op" => "wait", "got" => "timeout"}
      end
    end

    defp op(%{"op" => "ask"} = op, key, _, _, options) do
      case Loom.Journal.ask(options, key, %{"question" => key},
             answer_schema: %{"type" => "object", "required" => ["ok"]},
             timeout_ms: op["timeout_ms"]
           ) do
        {:ok, answer} -> %{"op" => "ask", "answer" => answer}
        :timeout -> %{"op" => "ask", "answer" => "timeout"}
      end
    end

    defp op(%{"op" => "count"}, key, _, _, options) do
      {:ok, %{"value" => value, "revision" => revision}} =
        Loom.Journal.update_memory(options, key, "counter", "count", &((&1 || 0) + 1))

      %{"op" => "count", "value" => value, "revision" => revision}
    end

    defp op(%{"op" => "note"} = op, key, name, envelope, options) do
      note = "note/#{envelope.workflow_id}/#{name}/#{key}"
      ttl = if op["ttl_ms"], do: [ttl_ms: op["ttl_ms"]], else: []

      {:ok, %{"written" => true}} =
        Loom.Journal.put_memory(options, key, "fuzz", note, %{"by" => envelope.workflow_id}, ttl)

      {:ok, %{"value" => read}} = Loom.Journal.get_memory(options, key <> ":read", "fuzz", note)
      %{"op" => "note", "key" => note, "read" => read}
    end

    # Write a scratch key, delete it, and read it back: gone. A later attempt
    # gets the same three answers from the journal.
    defp op(%{"op" => "forget"}, key, name, envelope, options) do
      scratch = "scratch/#{envelope.workflow_id}/#{name}/#{key}"

      {:ok, %{"written" => true, "revision" => written}} =
        Loom.Journal.put_memory(options, key, "fuzz", scratch, %{"tmp" => true})

      {:ok, deleted} = Loom.Journal.delete_memory(options, key <> ":del", "fuzz", scratch)
      {:ok, read} = Loom.Journal.get_memory(options, key <> ":read", "fuzz", scratch)

      %{
        "op" => "forget",
        "key" => scratch,
        "written" => written,
        "deleted" => deleted,
        "read" => read
      }
    end

    # Page through this run's notes, `limit` keys a page, each page recorded
    # under its own key.
    defp op(%{"op" => "list", "limit" => limit}, key, _, envelope, options) do
      prefix = "note/#{envelope.workflow_id}/"

      pages =
        Stream.unfold({nil, 1}, fn
          :done ->
            nil

          {cursor, page} ->
            after_ = if cursor, do: [after: cursor], else: []

            {:ok, %{"entries" => entries, "next" => next}} =
              Loom.Journal.list_memory(
                options,
                "#{key}:page:#{page}",
                "fuzz",
                [prefix: prefix, limit: limit] ++ after_
              )

            {entries, if(next, do: {next, page + 1}, else: :done)}
        end)
        |> Enum.take(50)

      listed =
        for page <- pages, e <- page, do: %{"key" => e["key"], "value" => e["value"]}

      %{"op" => "list", "prefix" => prefix, "pages" => length(pages), "listed" => listed}
    end

    defp op(%{"op" => "score"} = op, key, _, _, options) do
      {:ok, _} = Loom.Journal.score(options, key, "quality", op["value"])
      %{"op" => "score", "value" => op["value"]}
    end

    defp op(%{"op" => "patch"}, _key, name, _, options),
      do: %{"op" => "patch", "patched" => Loom.Journal.patched(options, "fuzz-#{name}")}

    defp op(%{"op" => "peek"}, key, _, _, options) do
      case Loom.Journal.receive_message(options, key, 0) do
        {:ok, message} ->
          %{"op" => "peek", "message_id" => message["message_id"], "value" => message["value"]}

        :empty ->
          %{"op" => "peek", "message_id" => nil}
      end
    end

    # Several provider calls at once, each journaled under its own key.
    defp op(%{"op" => "par", "calls" => n}, key, _, _, %{ledger: ledger} = options) do
      calls = Map.new(1..n, &{"#{key}/#{&1}", fn %{idempotency_key: k} -> provide(ledger, k) end})

      {:ok, results} =
        Loom.Journal.parallel(options, :idempotent_mutation, calls, concurrency: 2)

      %{"op" => "par", "calls" => results}
    end

    # One provider call per item, at most two at a time, results in item order.
    defp op(%{"op" => "jmap", "items" => n}, key, _, _, %{ledger: ledger} = options) do
      {:ok, results} =
        Loom.Journal.map(
          options,
          key,
          :idempotent_mutation,
          Enum.to_list(1..n),
          fn item, %{idempotency_key: k} ->
            {:ok, charge} = provide(ledger, k)
            {:ok, Map.put(charge, "item", item)}
          end,
          concurrency: 2
        )

      %{"op" => "jmap", "results" => results}
    end

    # Sleep until a time fixed in the plan (the journal holds it, so every
    # attempt must ask for the same one).
    defp op(%{"op" => "until", "at" => at}, key, _, envelope, options) do
      with {:error, error} <- Loom.Journal.sleep_until(options, key, at),
           do: swallowed(options, envelope, key, error)

      %{"op" => "until", "woke" => System.os_time(:millisecond)}
    end

    # Wait for an event about one account.
    defp op(%{"op" => "event"} = op, key, _, _, options) do
      filter = [Loom.EventTrigger.filter(["account"], op["account"])]

      case Loom.Journal.wait_for_event(options, key, "fuzz.agent", filter, op["timeout_ms"]) do
        {:ok, event} -> %{"op" => "event", "got" => event["id"], "payload" => event["payload"]}
        :timeout -> %{"op" => "event", "got" => "timeout"}
      end
    end

    # Start a child, then wait for the first of it, an event about one account
    # and a signal. The child is joined either way.
    defp op(%{"op" => "any"} = op, key, _, envelope, options) do
      case Loom.Journal.spawn(options, key, "leaf", %{"from" => key}) do
        {:ok, %{workflow_id: _}} ->
          filter = [Loom.EventTrigger.filter(["account"], op["account"])]

          branches = %{
            "event" => {:event, "fuzz.agent", filter},
            "child" => {:child, key},
            "go" => {:signal, "go"}
          }

          {got, value} =
            case Loom.Journal.wait_any(options, key <> ":any", branches, op["timeout_ms"]) do
              {:ok, got, value} -> {got, value}
              :timeout -> {"timeout", nil}
            end

          {:ok, joined} = Loom.Journal.join(options, key <> ":join", [key])
          child = Map.take(joined[key], ["status", "workflow_id"])
          %{"op" => "any", "got" => got, "value" => value, "children" => [child]}

        {:error, %{code: code} = error} ->
          swallowed(options, envelope, key, error)
          %{"op" => "any", "refused" => Atom.to_string(code)}
      end
    end

    # Hand out a waitpoint token (the tester finds it in the ledger), then wait
    # for its signal.
    defp op(%{"op" => "waitpoint"} = op, key, name, envelope, %{ledger: ledger} = options) do
      {:ok, token} = Loom.Journal.create_waitpoint(options, key, "wp")
      :ets.insert(ledger, {{:token, envelope.workflow_id, name, token}})

      case Loom.Journal.wait(options, key <> ":wait", "wp", op["timeout_ms"]) do
        {:ok, value} -> %{"op" => "waitpoint", "token" => token, "got" => value}
        :timeout -> %{"op" => "waitpoint", "token" => token, "got" => "timeout"}
      end
    end

    # Wait for a request and answer it with what was asked.
    defp op(%{"op" => "request"} = op, key, _, _, options) do
      case Loom.Journal.wait(options, key, "req", op["timeout_ms"]) do
        {:ok, value} ->
          responded =
            case Loom.Journal.respond(options, key, %{"echo" => value}) do
              :ok -> "ok"
              {:error, %{code: code}} -> Atom.to_string(code)
            end

          %{"op" => "request", "got" => value, "responded" => responded}

        :timeout ->
          %{"op" => "request", "got" => "timeout"}
      end
    end

    # Start a child run in code and wait for it.
    defp op(%{"op" => "spawn"}, key, _, envelope, options) do
      case Loom.Journal.spawn(options, key, "leaf", %{"from" => key}) do
        {:ok, %{workflow_id: _}} ->
          {:ok, joined} = Loom.Journal.join(options, key <> ":join", [key])
          %{"op" => "spawn", "children" => [Map.take(joined[key], ["status", "workflow_id"])]}

        {:error, %{code: code} = error} ->
          swallowed(options, envelope, key, error)
          %{"op" => "spawn", "refused" => Atom.to_string(code), "child" => nil}
      end
    end

    # Start two child runs and wait for both.
    defp op(%{"op" => "fan"}, key, _, envelope, options) do
      case Loom.Journal.fan_out(options, key, "leaf", [%{"i" => 0}, %{"i" => 1}]) do
        {:ok, children} ->
          %{
            "op" => "fan",
            "children" => Enum.map(children, &Map.take(&1, ["status", "workflow_id"]))
          }

        {:error, %{code: code} = error} ->
          swallowed(options, envelope, key, error)
          %{"op" => "fan", "refused" => Atom.to_string(code)}
      end
    end

    # An error the journal did not record, which this code goes on from.
    defp swallowed(%{ledger: ledger}, envelope, key, error),
      do:
        :ets.insert(ledger, {{:swallowed, envelope.workflow_id, envelope.attempt_id, key}, error})

    # A provider that deduplicates on the idempotency key, as Charge's does.
    defp provide(ledger, key) do
      :ets.insert_new(ledger, {{:provider, key}, "ch-#{System.unique_integer([:positive])}"})
      [{_, held}] = :ets.lookup(ledger, {:provider, key})
      {:ok, %{"key" => key, "id" => held}}
    end
  end

  # A loop's generator: proposes the candidate of its iteration.
  defmodule Generate do
    @behaviour Loom.Operation
    def execute(envelope, %{ledger: ledger}) do
      :ets.update_counter(ledger, {:attempt, envelope.attempt_id}, 1, {nil, 0})
      %{iteration: n} = envelope.loop
      Loom.Operation.result(envelope, :completed, %{"candidate" => n}, receipt_ref: "r")
    end

    def inspect(envelope, _),
      do: Loom.Operation.result(envelope, :safely_retryable, %{}, receipt_ref: "r")
  end

  # A loop's verifier: satisfied from iteration `satisfy_at` on. A stalled loop
  # reports the same progress every time.
  defmodule Verify do
    @behaviour Loom.Operation
    def execute(envelope, %{ledger: ledger}) do
      :ets.update_counter(ledger, {:attempt, envelope.attempt_id}, 1, {nil, 0})
      %{iteration: n} = envelope.loop
      step = envelope.input["step"]
      decision = if n >= step["satisfy_at"], do: :satisfied, else: :repair
      progress = if step["stall"], do: "same", else: "p-#{n}"

      Loom.Operation.result(
        envelope,
        :completed,
        %{"iteration" => n, "decision" => Atom.to_string(decision)},
        receipt_ref: "r",
        progress: %{
          candidate_digest: digest("c-#{n}"),
          progress_digest: digest(progress),
          decision: decision
        }
      )
    end

    def inspect(envelope, _),
      do: Loom.Operation.result(envelope, :safely_retryable, %{}, receipt_ref: "r")

    defp digest(text), do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)
  end

  # A payment API on a local port, the destination of http steps. It charges
  # once per Idempotency-Key and answers with that charge. Per key, its attempt
  # number decides (so a seed replays the same way) whether it answers, fails
  # with a 503 before charging, or charges and drops the response.
  defmodule PayAPI do
    def start(ledger) do
      opts = [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]
      {:ok, listen} = :gen_tcp.listen(0, opts)
      {:ok, port} = :inet.port(listen)
      pid = spawn(fn -> accept(listen, ledger) end)
      :ok = :gen_tcp.controlling_process(listen, pid)
      {port, listen}
    end

    defp accept(listen, ledger) do
      case :gen_tcp.accept(listen) do
        {:ok, socket} ->
          handler = spawn(fn -> receive(do: (:go -> serve(socket, ledger))) end)
          :ok = :gen_tcp.controlling_process(socket, handler)
          send(handler, :go)
          accept(listen, ledger)

        {:error, :closed} ->
          :ok

        _ ->
          accept(listen, ledger)
      end
    end

    defp serve(socket, ledger) do
      with {:ok, head} <- read_head(socket, "") do
        [_request | lines] = String.split(head, "\r\n")

        headers =
          Map.new(lines, fn line ->
            [k, v] = String.split(line, ":", parts: 2)
            {String.downcase(k), String.trim(v)}
          end)

        key = headers["idempotency-key"]
        n = :ets.update_counter(ledger, {:http_seen, key}, 1, {nil, 0})

        case rem(:erlang.phash2({key, n}), 6) do
          0 ->
            reply(socket, 503, "")

          1 ->
            charge(ledger, key)

          _ ->
            reply(socket, 200, JSON.encode!(charge(ledger, key)))
        end
      end

      :gen_tcp.close(socket)
    end

    defp charge(ledger, key) do
      :ets.insert_new(ledger, {{:provider, key}, "ch-#{System.unique_integer([:positive])}"})
      [{_, held}] = :ets.lookup(ledger, {:provider, key})
      %{"key" => key, "id" => held}
    end

    # Reads the head and whatever body arrived with it; the body is ignored.
    defp read_head(socket, acc) do
      case :binary.split(acc, "\r\n\r\n") do
        [head, _] ->
          {:ok, head}

        _ ->
          case :gen_tcp.recv(socket, 0, 5_000) do
            {:ok, data} -> read_head(socket, acc <> data)
            error -> error
          end
      end
    end

    defp reply(socket, status, body) do
      :gen_tcp.send(
        socket,
        "HTTP/1.1 #{status} X\r\ncontent-type: application/json\r\nretry-after: 0\r\n" <>
          "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n#{body}"
      )
    end
  end

  # Records engine error reports (crashed processes) while a scenario runs.
  defmodule Crashes do
    def log(%{level: level} = event, %{config: %{table: table}})
        when level in [:error, :critical, :alert, :emergency] do
      :ets.insert(table, {System.unique_integer([:monotonic]), event})
    end

    def log(_, _), do: :ok
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "fuzz"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 32,
    max_attempts: 3,
    max_duration_ms: 600_000,
    max_output_bytes: 8192,
    max_cost_microunits: 10_000
  }

  @terminal [:completed, :failed, :cancelled, :rejected]

  test "random scenarios keep every invariant" do
    runs = String.to_integer(System.get_env("LOOM_FUZZ_RUNS", "3"))
    actions = String.to_integer(System.get_env("LOOM_FUZZ_ACTIONS", "40"))

    seeds =
      case System.get_env("LOOM_FUZZ_SEED") do
        nil -> for _ <- 1..runs, do: :rand.uniform(1_000_000_000)
        seed -> [String.to_integer(seed)]
      end

    for seed <- seeds do
      try do
        scenario(seed, actions)
      rescue
        error ->
          reraise ExUnit.AssertionError,
                  [
                    message:
                      "scenario seed #{seed} failed (LOOM_FUZZ_SEED=#{seed} replays it):\n" <>
                        Exception.format(:error, error, __STACKTRACE__)
                  ],
                  __STACKTRACE__
      end
    end
  end

  defp scenario(seed, actions) do
    :rand.seed(:exsss, {seed, seed * 7 + 1, seed * 13 + 3})
    ledger = :ets.new(:ledger, [:public, :set])
    crashes = :ets.new(:crashes, [:public, :ordered_set])
    handler = :"fuzz_crashes_#{seed}"
    :ok = :logger.add_handler(handler, Crashes, %{config: %{table: crashes}})

    options = %{ledger: ledger}
    {pay_port, pay_listen} = PayAPI.start(ledger)
    # Each scenario restarts under one recovery mode: runs resume where they
    # safely can, or every active run is suspended for an operator.
    recovery = Enum.random([:automatic, :explicit])

    # The shared definition's flow control, per account in the run input.
    flow =
      Enum.random([
        nil,
        [max_running: 1],
        [max_running: 2, strategy: :cancel_newest],
        [max_running: 1, strategy: :cancel_in_progress],
        [rate: %{limit: 2, period_ms: 1_000}],
        [debounce: %{wait_ms: 200, max_wait_ms: 1_000}]
      ])

    # LOOM_FUZZ_FLOW=<strategy> keeps every scenario on that strategy.
    flow =
      case System.get_env("LOOM_FUZZ_FLOW") do
        nil -> flow
        strategy -> [max_running: 1, strategy: String.to_existing_atom(strategy)]
      end

    Process.put(:fuzz_flow, flow)
    # What a step denied by the budget or a capacity limit does: fail, or
    # suspend its run for an operator to continue.
    Process.put(:fuzz_admission, Enum.random([:fail, :suspend]))
    # Or, in every other seed, a step beyond a capacity limit waits for room.
    when_full =
      case System.get_env("LOOM_FUZZ_WHEN_FULL") do
        nil -> if rem(seed, 2) == 0, do: :wait, else: :refuse
        "wait" -> :wait
        "refuse" -> :refuse
      end

    Process.put(:fuzz_when_full, when_full)

    spec = [
      id: Loom.PostgresTestStorage.id(),
      storage: Loom.PostgresTestStorage.storage(),
      authorization: %{module: Policy, options: %{}},
      fault_injection: true,
      restart_recovery: recovery,
      # A tight limit where steps wait, so that most scenarios have some waiting.
      capacity: %{
        max_workers: 8,
        when_full: when_full,
        max_outstanding: if(when_full == :wait, do: 2, else: :infinity)
      },
      rate_limits: %{"fuzz-rate" => %{limit: 3, period_ms: 1_000}},
      circuit_breakers: %{
        "fuzz-dep" => %{
          failure_threshold: 2,
          window_ms: 10_000,
          open_ms: 1_000,
          max_open_ms: 2_000
        }
      },
      operations: %{
        # Each work attempt reserves 2 microunits of the instance budget and uses 1.
        {"work", "1"} => %{
          module: Work,
          options: options,
          effect: :idempotent_mutation,
          reserve_microunits: 2
        },
        {"lookup", "1"} => %{module: Lookup, options: options, effect: :read_only},
        {"record", "1"} => %{module: Record, options: options, effect: :read_only},
        {"handle", "1"} => %{module: Handle, options: options, effect: :read_only},
        {"http.pay", "1"} =>
          Loom.HTTP.operation(
            base_url: "http://127.0.0.1:#{pay_port}",
            allow: [{"POST", "/v1/charges"}],
            idempotency_header: "Idempotency-Key",
            timeout_ms: 2_000
          ),
        {"gen", "1"} => %{module: Generate, options: options, effect: :read_only},
        {"verify", "1"} => %{module: Verify, options: options, effect: :read_only},
        # The shortest lease: an abandoned claim soon goes through the lost-worker rules.
        {"remote", "1"} => %{
          module: Remote,
          options: options,
          effect: :idempotent_mutation,
          dispatch: :remote,
          lease_ms: 3000
        },
        {"undo", "1"} => %{module: Undo, options: options, effect: :idempotent_mutation},
        {"agent", "1"} => %{
          module: Agent,
          options: options,
          effect: :idempotent_mutation,
          journaled: true
        },
        {"session", "1"} => %{
          module: Session,
          options: options,
          effect: :read_only,
          journaled: true
        },
        {"charge", "1"} => %{
          module: Charge,
          options: options,
          effect: :idempotent_mutation,
          journaled: true
        }
      }
    ]

    # One scenario in four starts with a roomy instance budget: work attempts
    # reserve and settle usage from the first step, so they can be corrected.
    # (Operations without a reservation are then denied.)
    budget = if :rand.uniform(4) == 1, do: 1_000_000
    spec = if budget, do: Keyword.put(spec, :budget_microunits, budget), else: spec

    # Each scenario has a scope of its own, so scenarios sharing a database
    # never see each other's runs or command IDs.
    resource = "fuzz-#{seed}-#{System.unique_integer([:positive])}"
    ctx = put_in(@context.scope.resource, resource)

    # A service another team runs in its own scope: flaky work, then a charge.
    svc_ctx = %{
      schema_version: 1,
      scope: %{application: "svc", tenant: "t", resource: resource},
      actor: %{id: "svc", authority_ref: "grant"}
    }

    spec =
      Keyword.put(spec, :services, %{
        "fuzz.svc" => %{
          scope: %{svc_ctx.scope | tenant: :caller},
          actor: svc_ctx.actor,
          definition:
            new("fuzz-svc")
            |> Loom.Workflow.operation("work", "work", "1",
              input: %{"name" => "work", "fail" => 1},
              retry: %{max_attempts: 3, initial_delay_ms: 50}
            )
            |> Loom.Workflow.operation("charge", "charge", "1",
              input: %{"calls" => 2, "undo" => false, "rate" => false, "breaker" => false},
              dependencies: ["work"]
            )
        }
      })

    state = %{
      ctx: ctx,
      svc_ctx: svc_ctx,
      seed: seed,
      spec: spec,
      i: start(spec),
      ledger: ledger,
      crashes: crashes,
      runs: %{},
      defs: %{},
      cancelled: MapSet.new(),
      messages: %{},
      claims: %{},
      schedules: %{},
      # message_with_start keys: the latest run and generation of each.
      message_keys: %{},
      # Manual schedule triggers {schedule_id, receipt} and backfills
      # {schedule_id, command_id, expected slots}.
      manual: [],
      backfills: [],
      # Published events (id => payload and reply) and which triggers are enabled.
      events: %{},
      triggers: %{"t-gold" => true, "t-batch" => true},
      # Operator overrides of the breaker: {state, asked_at, answered_at}.
      overrides: [],
      # Run metadata as the tester set it (only the tester writes it).
      metadata: %{},
      # Every budget and outstanding-capacity limit in force at some point.
      budgets: MapSet.new([budget || :null]),
      outstanding: MapSet.new([:null, 2]),
      max_rate: 3,
      submissions: [],
      decisions: [],
      seen: %{},
      rewound: MapSet.new(),
      log: []
    }

    try do
      triggers(state)

      state =
        Enum.reduce(1..actions, state, fn n, state ->
          state = act(state, n)
          check(state)
        end)

      state = settle(state)
      state = recover_all(state)
      final(state)
      summary(state)
    after
      :logger.remove_handler(handler)
      stop_supervised(:loom)
      :gen_tcp.close(pay_listen)
    end
  end

  ## Instance

  defp start(spec), do: start_supervised!(Supervisor.child_spec({Loom, spec}, id: :loom))

  defp durable?(spec), do: match?({:postgres, _}, spec[:storage])

  ## Random workflows

  @undo %{operation: "undo", operation_version: "1"}

  defp definition(n) do
    count = Enum.random(1..5)

    name = Enum.random(["fuzz-#{n}", "fuzz-#{n}", "fuzz-shared"])

    Enum.reduce(1..count, {ends(new(name)), []}, fn k, {d, ids} ->
      id = "s#{k}"

      deps =
        if ids == [], do: [], else: Enum.take_random(ids, Enum.random(0..min(2, length(ids))))

      lookups = for s <- d.steps, s[:operation] == "lookup", do: s.id

      kinds =
        [:work, :work, :charge, :charge, :sleep, :gate, :wait, :lookup, :child, :session] ++
          [:timed_wait, :agent, :agent, :agent, :remote, :remote, :loop, :loop, :service] ++
          [:http, :http] ++
          if(lookups == [], do: [], else: [:map, :map])

      d =
        case Enum.random(kinds) do
          :work ->
            fail = Enum.random([0, 0, 0, 1, 2])
            retry = if fail > 0, do: [retry: %{max_attempts: 3, initial_delay_ms: 50}], else: []
            undo = if Enum.random(1..3) == 1, do: [compensate: @undo], else: []

            rate =
              if Enum.random(1..2) == 1, do: [rate_limits: [%{limiter: "fuzz-rate"}]], else: []

            guard = if Enum.random(1..2) == 1, do: [circuit_breaker: "fuzz-dep"], else: []

            Loom.Workflow.operation(
              d,
              id,
              "work",
              "1",
              [input: %{"name" => id, "fail" => fail}, dependencies: deps] ++
                retry ++ undo ++ rate ++ guard
            )

          # A generate/verify loop satisfied at iteration satisfy_at, which may
          # be past its last iteration; a stalled one may be stopped early.
          :loop ->
            max = Enum.random(1..3)

            Loom.Workflow.loop(
              d,
              id,
              %{operation: "gen", operation_version: "1", input: %{"name" => id}},
              %{
                operation: "verify",
                operation_version: "1",
                input: %{
                  "satisfy_at" => Enum.random(1..(max + 1)),
                  "stall" => Enum.random(1..4) == 1
                }
              },
              max_iterations: max,
              dependencies: deps
            )

          :service ->
            Loom.Workflow.service(d, id, "fuzz.svc", dependencies: deps)

          :http ->
            Loom.Workflow.http(d, id, "http.pay",
              method: "POST",
              path: "/v1/charges",
              body: %{"amount" => 1},
              retry: %{max_attempts: 3, initial_delay_ms: 10},
              dependencies: deps
            )

          :remote ->
            retry = Enum.random([[], [retry: %{max_attempts: 3, initial_delay_ms: 0}]])

            Loom.Workflow.operation(
              d,
              id,
              "remote",
              "1",
              [input: %{"name" => id}, dependencies: deps] ++ retry
            )

          :charge ->
            # Units used, settled after each charge: a refund, none, or more.
            settle =
              case Enum.random([nil, nil, 0, 1, 2]) do
                nil -> %{}
                used -> %{"settle" => used}
              end

            Loom.Workflow.operation(d, id, "charge", "1",
              input:
                Map.merge(settle, %{
                  "calls" => Enum.random(1..3),
                  "undo" => Enum.random([true, false]),
                  "rate" => Enum.random(1..3) == 1,
                  "breaker" => Enum.random(1..3) == 1
                }),
              dependencies: deps
            )

          :lookup ->
            cache =
              Enum.random([
                [],
                [cache: %{ttl_ms: 60_000}],
                [cache: %{ttl_ms: 60_000, key: [["step", "key"]]}],
                [cache: %{ttl_ms: 60_000, key: [["step", "key"]]}]
              ])

            Loom.Workflow.operation(
              d,
              id,
              "lookup",
              "1",
              [input: %{"key" => Enum.random(1..3)}, dependencies: deps] ++ cache
            )

          :child ->
            Loom.Workflow.child(d, id, child_definition(), %{}, deps)

          :agent ->
            plan = agent_plan()

            children =
              Enum.sum(for op <- plan, do: %{"spawn" => 1, "any" => 1, "fan" => 2}[op["op"]] || 0)

            spawn =
              if children > 0,
                do: [
                  spawn: %{
                    max_children: children,
                    definitions: [%{name: "leaf", definition: child_definition()}]
                  }
                ],
                else: []

            Loom.Workflow.operation(
              d,
              id,
              "agent",
              "1",
              [input: %{"name" => id, "plan" => plan}, dependencies: deps] ++ spawn
            )

          :session ->
            Loom.Workflow.operation(d, id, "session", "1",
              input: %{"turns" => Enum.random(1..3)},
              dependencies: deps
            )

          # A wait that may time out and go on, and a branch that runs only then.
          :timed_wait ->
            d
            |> Loom.Workflow.wait(id, "go", Enum.random([150, 400, 600_000]), deps,
              on_timeout: :continue
            )
            |> Loom.Workflow.operation(id <> "b", "work", "1",
              input: %{"name" => id <> "b", "fail" => 0},
              dependencies: [id],
              run_if: Loom.Workflow.run_if(id, ["timed_out"], true)
            )

          :map ->
            from = Enum.random(lookups)

            Loom.Workflow.map(d, id, child_definition(), {from, ["items"]},
              max_items: 4,
              dependencies: Enum.uniq([from | deps]),
              on_item_failure: Enum.random([:fail, :continue])
            )

          :sleep ->
            Loom.Workflow.sleep(d, id, Enum.random([50, 200, 600]), dependencies: deps)

          :gate ->
            Loom.Workflow.gate(d, id, "review", dependencies: deps)

          :wait ->
            Loom.Workflow.wait(d, id, "go", 600_000, deps)
        end

      {d, ids ++ [id]}
    end)
    |> elem(0)
  end

  # The ways a run ends other than through its steps: an event about its stop key
  # cancels it, its deadline passes; and a handler that runs when it failed.
  defp ends(d) do
    d =
      if :rand.uniform(2) == 1,
        do:
          Map.put(d, :cancel_on, [
            %{event_type: "fuzz.stop", match: [%{event: ["stop"], input: ["stop"]}]}
          ]),
        else: d

    d =
      if :rand.uniform(6) == 1,
        do: put_in(d.limits.max_duration_ms, Enum.random(1_000..6_000)),
        else: d

    if :rand.uniform(3) == 1 do
      handler =
        Loom.Workflow.new("fuzz-handler",
          definition_version: "1",
          policy_version: "1",
          limits: @limits
        )

      Map.put(d, :on_failure, Loom.Workflow.operation(handler, "handle", "handle", "1"))
    else
      d
    end
  end

  # One to four journal ops for an agent step, in random order.
  defp agent_plan do
    ops =
      [:wait, :wait, :ask, :ask, :count, :count, :note, :score, :patch, :peek] ++
        [:par, :jmap, :until, :event, :event, :waitpoint, :waitpoint, :request, :request] ++
        [:spawn, :fan, :any, :any, :note, :forget, :list, :list]

    for _ <- 1..Enum.random(1..4) do
      case Enum.random(ops) do
        :par ->
          %{"op" => "par", "calls" => Enum.random(1..3)}

        :jmap ->
          %{"op" => "jmap", "items" => Enum.random(1..3)}

        :until ->
          %{"op" => "until", "at" => System.os_time(:millisecond) + Enum.random([50, 400, 1_500])}

        :event ->
          %{
            "op" => "event",
            "account" => Enum.random(["a1", "a2"]),
            "timeout_ms" => Enum.random([300, 600_000, 600_000])
          }

        :any ->
          %{
            "op" => "any",
            "account" => Enum.random(["a1", "a2"]),
            "timeout_ms" => Enum.random([300, 600_000, 600_000])
          }

        :waitpoint ->
          %{"op" => "waitpoint", "timeout_ms" => Enum.random([300, 600_000, 600_000])}

        :request ->
          %{"op" => "request", "timeout_ms" => Enum.random([300, 600_000, 600_000])}

        :spawn ->
          %{"op" => "spawn"}

        :fan ->
          %{"op" => "fan"}

        :wait ->
          %{"op" => "wait", "timeout_ms" => Enum.random([300, 600_000, 600_000])}

        :ask ->
          %{"op" => "ask", "timeout_ms" => Enum.random([300, 600_000, 600_000])}

        :count ->
          %{"op" => "count"}

        :note ->
          Enum.random([
            %{"op" => "note"},
            %{"op" => "note"},
            %{"op" => "note", "ttl_ms" => 1_000}
          ])

        :forget ->
          %{"op" => "forget"}

        :list ->
          %{"op" => "list", "limit" => Enum.random([1, 2, 20])}

        :score ->
          %{"op" => "score", "value" => Enum.random(0..10) / 10}

        :patch ->
          %{"op" => "patch"}

        :peek ->
          %{"op" => "peek"}
      end
    end
  end

  # A small child run: some work, sometimes waiting for a signal first.
  defp child_definition do
    c =
      new("fuzz-child")
      |> Loom.Workflow.operation(
        "c1",
        "work",
        "1",
        [
          input: %{"name" => "c1", "fail" => Enum.random([0, 0, 1])},
          retry: %{max_attempts: 3, initial_delay_ms: 50}
        ] ++ if(Enum.random([true, false]), do: [circuit_breaker: "fuzz-dep"], else: [])
      )

    if Enum.random([true, false]), do: Loom.Workflow.wait(c, "c2", "go", 600_000, ["c1"]), else: c
  end

  defp new(name) do
    flow =
      case {name, Process.get(:fuzz_flow)} do
        {"fuzz-shared", [_ | _] = flow} -> [flow: Loom.Workflow.flow(["account"], flow)]
        _ -> []
      end

    Loom.Workflow.new(
      name,
      [
        definition_version: "1",
        policy_version: "1",
        limits: @limits,
        admission_policy: Process.get(:fuzz_admission, :fail)
      ] ++ flow
    )
  end

  ## Actions

  defp act(state, n) do
    weighted = [
      {:submit, 6},
      {:resubmit, 2},
      {:decide, 5},
      {:redecide, 1},
      {:signal, 4},
      {:message, 3},
      {:answer, 3},
      {:worker, 5},
      {:cancel, 1},
      {:pause, 2},
      {:unpause, 3},
      {:rewind, 2},
      {:resume, 3},
      {:fault, 3},
      {:tick, 4},
      {:clear_cache, 1},
      {:fork, 2},
      {:move_timer, 2},
      {:breakpoint, 2},
      {:resolve, 1},
      {:hold_definition, 2},
      {:schedule, 2},
      {:breaker, 2},
      {:rate_limit, 1},
      {:worker_build, 2},
      {:publish, 5},
      {:toggle_trigger, 1},
      {:waitpoint, 3},
      {:request, 3},
      {:agent_event, 4},
      {:stop_event, 2},
      {:bulk, 3},
      {:schedule_retry, 2},
      {:cancel_effect, 1},
      {:metadata, 3},
      {:budget, 1},
      {:capacity, 1},
      {:outstanding, 1},
      {:submit_many, 2},
      {:message_start, 2},
      {:trigger_schedule, 1},
      {:backfill, 2},
      {:replay, 2},
      {:recover_build, 2},
      {:stream, 2},
      {:memory, 2},
      {:correct_usage, 4},
      {:query, 3}
    ]

    weighted = if durable?(state.spec), do: [{:restart, 2} | weighted], else: weighted
    state = expire_schedules(state)
    action = pick(weighted)
    {result, state} = run_action(action, state, n)
    check_shape(state, action, result)
    %{state | log: [{n, action, summarize(result)} | state.log]}
  end

  # A schedule runs for 5 to 15 s, then is disabled: one firing every second
  # for a whole scenario would start a thousand runs.
  defp expire_schedules(state) do
    now = System.monotonic_time(:millisecond)

    Enum.reduce(state.schedules, state, fn
      {id, %{enabled: true, until: until}}, state when now > until ->
        {:ok, snap} = Reads.schedule(state.i, state.ctx, id)

        off =
          not snap.enabled or
            match?(
              {:ok, _},
              Loom.set_schedule(
                state.i,
                state.ctx,
                Loom.Schedule.change(snap, "expire-#{id}-#{now}", false, "fuzz")
              )
            )

        # Refused (its revision moved on): tried again before the next action.
        if off, do: put_in(state.schedules[id].enabled, false), else: state

      _, state ->
        state
    end)
  end

  defp pick(weighted) do
    total = Enum.sum(Enum.map(weighted, &elem(&1, 1)))
    roll = :rand.uniform(total)

    Enum.reduce_while(weighted, roll, fn {action, w}, left ->
      if left <= w, do: {:halt, action}, else: {:cont, left - w}
    end)
  end

  defp run_action(:submit, state, n) do
    d = definition(n)
    input = %{"account" => Enum.random(["a1", "a2"]), "stop" => "stop-#{n}"}
    command = Loom.Workflow.submission(d, "sub-#{n}", "run-#{n}", input, submit_options(n))
    {:ok, gate} = Reads.definition_pause(state.i, state.ctx, d.name)
    {:ok, setting} = Reads.worker_build(state.i, state.ctx)
    result = Loom.submit(state.i, state.ctx, command)
    held(state, gate, result)
    pinned(state, setting, result)

    case result do
      {:ok, %{workflow_id: run} = receipt} ->
        :ets.insert(state.ledger, {{:account, run}, input["account"]})
        if d[:cancel_on], do: :ets.insert(state.ledger, {{:stop, run}, input["stop"]})

        {result,
         %{
           state
           | runs: Map.put(state.runs, run, true),
             defs: Map.put(state.defs, run, d),
             submissions: [{command, receipt} | state.submissions]
         }}

      _ ->
        {result, state}
    end
  end

  defp run_action(:resubmit, %{submissions: []} = state, _), do: {:skip, state}

  # Publish a new event, or deliver one again (as a webhook does), sometimes
  # with a changed payload under the same ID. Each event keeps, per trigger that
  # took it, the run it went into (or :batched until its batch starts).
  defp run_action(:publish, state, n) do
    case {Map.keys(state.events), :rand.uniform(4)} do
      {[_ | _] = ids, 1} ->
        id = Enum.random(ids)
        %{payload: payload, taken: taken} = state.events[id]
        changed = :rand.uniform(3) == 1
        sent = if changed, do: %{payload | "n" => -1}, else: payload

        case publish(state, id, sent) do
          {:ok, %{runs: runs}} = result ->
            by = Map.new(runs, &{&1.trigger_id, &1})

            for {trigger, was} <- taken, state.triggers[trigger] do
              reply = by[trigger]

              ok =
                cond do
                  changed ->
                    match?(%{status: :rejected, reason: :idempotency_conflict}, reply)

                  trigger == "t-gold" ->
                    match?(%{status: :accepted, workflow_id: ^was}, reply)

                  true ->
                    match?(%{duplicate: true, status: :batched}, reply) or
                      (match?(%{duplicate: true, status: :accepted}, reply) and
                         was in [:batched, reply.workflow_id])
                end

              unless ok,
                do:
                  fail!(
                    state,
                    "event #{id} again (changed=#{changed}) gave #{trigger} " <>
                      "#{inspect(reply)}, it took it as #{inspect(was)}"
                  )
            end

            {result, put_in(state.events[id].taken, taken(state, runs, taken))}

          other ->
            {other, state}
        end

      _ ->
        id = "evt-#{n}"

        payload = %{
          "tier" => Enum.random(["gold", "silver"]),
          "account" => Enum.random(["a1", "a2"]),
          "n" => n
        }

        case publish(state, id, payload) do
          {:ok, %{runs: runs}} = result ->
            gold = for r <- runs, r.trigger_id == "t-gold", do: r.status
            batch = for r <- runs, r.trigger_id == "t-batch", do: r.status
            wants_gold = state.triggers["t-gold"] and payload["tier"] == "gold"

            unless (wants_gold and gold == [:accepted]) or (not wants_gold and gold == []),
              do: fail!(state, "event #{id} (#{inspect(payload)}) gave t-gold #{inspect(gold)}")

            unless (state.triggers["t-batch"] and
                      match?([s] when s in [:batched, :accepted], batch)) or
                     (not state.triggers["t-batch"] and batch == []),
                   do: fail!(state, "event #{id} gave t-batch #{inspect(batch)}")

            {result,
             put_in(state.events[id], %{payload: payload, taken: taken(state, runs, %{})})}

          other ->
            {other, state}
        end
    end
  end

  # Enable or disable a trigger at its revision.
  defp run_action(:toggle_trigger, state, n) do
    id = Enum.random(["t-gold", "t-batch"])
    {:ok, trigger} = Loom.event_trigger(state.i, state.ctx, id)

    result =
      Loom.set_event_trigger(
        state.i,
        state.ctx,
        Loom.EventTrigger.change(trigger, "toggle-#{n}", not trigger.enabled, "fuzz")
      )

    triggers =
      if match?({:ok, _}, result),
        do: Map.put(state.triggers, id, not trigger.enabled),
        else: state.triggers

    {result, %{state | triggers: triggers}}
  end

  # Deploy: make b1, b2 or no build current, sometimes ramping the other build
  # to half the new runs, rolled back once half of two or more of them fail.
  # Run a recorded run's definition again as a new run, as after a fix. The
  # same command answers the same run.
  defp run_action(:replay, state, n) do
    case for(s <- snapshots(state), Map.has_key?(state.defs, s.workflow_id), do: s) do
      [] ->
        {:skip, state}

      runs ->
        snap = Enum.random(runs)
        from = snap.workflow_id
        command = %{schema_version: 1, command_id: "replay-#{n}", workflow_id: from}
        result = Loom.replay(state.i, state.ctx, command)

        case result do
          {:ok, %{workflow_id: new}} ->
            again = Loom.replay(state.i, state.ctx, command)

            unless again == result,
              do:
                fail!(
                  state,
                  "replay-#{n} of #{from} again returned #{inspect(again)}, first #{inspect(result)}"
                )

            :ets.insert(state.ledger, {{:replayed, new}, from})

            account(state, from) &&
              :ets.insert(state.ledger, {{:account, new}, account(state, from)})

            {result,
             %{
               state
               | runs: Map.put(state.runs, new, true),
                 defs: Map.put(state.defs, new, state.defs[from])
             }}

          _ ->
            {result, state}
        end
    end
  end

  # Recover from a bad build. Mostly the other build is deployed first, as an
  # operator would.
  defp run_action(:recover_build, state, n) do
    bad = Enum.random(["b1", "b2"])
    if :rand.uniform(4) > 1, do: deploy_other(state, bad, "good-#{n}")
    statuses = Enum.take_random([:failed, :completed, :cancelled, :rejected], Enum.random(1..3))
    recover(state, bad, statuses, Enum.random(1..4), "recover-#{n}")
  end

  # Read a run's output stream from a point: entries follow the cursor, in
  # order, each one what an attempt emitted.
  defp run_action(:stream, state, _n) do
    case snapshots(state) do
      [] ->
        {:skip, state}

      snaps ->
        snap = Enum.random(snaps)
        from = Enum.random(0..3)
        options = [after: from, limit: Enum.random(1..5), wait_ms: Enum.random([0, 0, 50])]
        result = Reads.stream(state.i, state.ctx, snap.workflow_id, options)

        with {:ok, %{entries: entries, next_after: next}} <- result do
          seqs = Enum.map(entries, & &1.sequence)

          unless seqs == Enum.to_list((from + 1)..(from + length(seqs))//1) and
                   next == (List.last(seqs) || from),
                 do:
                   fail!(
                     state,
                     "stream of #{snap.workflow_id} after #{from}: #{inspect(seqs)}, next #{next}"
                   )

          check_entries(state, snap.workflow_id, entries)
        end

        {result, state}
    end
  end

  defp run_action(:worker_build, state, n) do
    {:ok, setting} = Reads.worker_build(state.i, state.ctx)
    current = Enum.random(["b1", "b2", :null])

    command = %{
      command_id: "build-#{n}",
      expected_revision: setting.revision,
      current: current,
      reason: "fuzz"
    }

    command =
      if current != :null and :rand.uniform(2) == 1,
        do:
          Map.put(command, :ramp, %{
            build: if(current == "b1", do: "b2", else: "b1"),
            percent: 50,
            rollback: %{min_runs: 2, max_failure_percent: 50}
          }),
        else: Map.put(command, :ramp, :null)

    {Loom.set_worker_build(state.i, state.ctx, command), state}
  end

  # An operator forces the breaker open or closed, or hands it back to its
  # failures (auto). The times bracket the command for the checks.
  defp run_action(:breaker, state, n) do
    target = Enum.random([:open, :open, :closed, :auto])
    asked = System.system_time(:millisecond)

    result =
      Loom.set_circuit_breaker(state.i, state.ctx, %{
        command_id: "breaker-#{n}",
        circuit_breaker: "fuzz-dep",
        state: target,
        reason: "fuzz"
      })

    answered = System.system_time(:millisecond)

    overrides =
      if match?({:ok, _}, result),
        do: state.overrides ++ [{target, asked, answered}],
        else: state.overrides

    {result, %{state | overrides: overrides}}
  end

  # The provider changes the limit at runtime.
  defp run_action(:rate_limit, state, n) do
    {:ok, %{revision: revision}} = Reads.rate_limits(state.i, state.ctx)
    limit = Enum.random(1..5)

    result =
      Loom.set_rate_limit(state.i, state.ctx, %{
        command_id: "rate-#{n}",
        expected_revision: revision,
        limiter: "fuzz-rate",
        limit: limit,
        period_ms: 1_000,
        reason: "fuzz"
      })

    max_rate = if match?({:ok, _}, result), do: max(state.max_rate, limit), else: state.max_rate
    {result, %{state | max_rate: max_rate}}
  end

  # Create a one-off or a short interval schedule (random overlap and misfire
  # policies), or disable one. Its runs join the scenario like any other.
  defp run_action(:schedule, state, n) do
    live = for {id, %{enabled: true}} <- state.schedules, do: id

    if live != [] and :rand.uniform(2) == 1 do
      id = Enum.random(live)
      {:ok, snap} = Reads.schedule(state.i, state.ctx, id)
      change = Loom.Schedule.change(snap, "schedule-off-#{n}", false, "fuzz")
      result = Loom.set_schedule(state.i, state.ctx, change)
      {result, put_in(state.schedules[id].enabled, false)}
    else
      id = "schedule-#{n}"
      d = definition(n)
      now = System.system_time(:millisecond)
      at = now + Enum.random(0..800)
      interval = Enum.random(1_000..2_000)

      options = [
        misfire: Enum.random([:coalesce, :skip]),
        # Shorter than the shortest interval, as a schedule requires.
        misfire_grace_ms: Enum.random([0, 500, 900]),
        enabled: true,
        reason: "fuzz"
      ]

      {kind, command} =
        if :rand.uniform(2) == 1 do
          {:once, Loom.Schedule.once(d, id, "create-#{n}", %{}, at, options)}
        else
          overlap = Enum.random([:allow, :forbid, :buffer_one, :cancel_other])

          {overlap,
           Loom.Schedule.create(
             d,
             id,
             "create-#{n}",
             %{},
             [
               interval_ms: interval,
               start_at_unix_ms: now + 200,
               overlap: overlap
             ] ++
               options
           )}
        end

      result = Loom.create_schedule(state.i, state.ctx, command)

      schedules =
        if match?({:ok, _}, result),
          do:
            Map.put(state.schedules, id, %{
              kind: kind,
              slots: if(kind == :once, do: {:once, at}, else: {:interval, now + 200, interval}),
              enabled: true,
              until: System.monotonic_time(:millisecond) + Enum.random(5_000..15_000)
            }),
          else: state.schedules

      {result, %{state | schedules: schedules}}
    end
  end

  # Pause or resume a definition that recurs (children, the shared name):
  # hold new runs (sometimes releasing at a rate or expiring them), or refuse them.
  defp run_action(:hold_definition, state, n) do
    name = Enum.random(["fuzz-child", "fuzz-shared"])
    {:ok, current} = Reads.definition_pause(state.i, state.ctx, name)

    command =
      if current.paused do
        %{paused: false}
      else
        Map.put(
          Enum.random([
            %{mode: :hold},
            %{mode: :hold, release_per_second: 2},
            %{mode: :hold, max_hold_ms: 1_000},
            %{mode: :hold, max_held: 1},
            %{mode: :reject}
          ]),
          :paused,
          true
        )
      end

    {Loom.set_definition_pause(
       state.i,
       state.ctx,
       Map.merge(command, %{
         command_id: "definition-#{n}",
         name: name,
         expected_revision: current.revision,
         reason: "fuzz"
       })
     ), state}
  end

  defp run_action(:resubmit, state, _) do
    {command, receipt} = Enum.random(state.submissions)
    result = Loom.submit(state.i, state.ctx, command)

    unless result == {:ok, receipt} do
      fail!(
        state,
        "resubmitting #{command.command_id} returned #{inspect(result)}, " <>
          "first receipt #{inspect(receipt)}"
      )
    end

    {result, state}
  end

  defp run_action(:decide, state, n) do
    with {:ok, snap, step} <- waiting(state, &(&1.status == :waiting_gate)),
         {:ok, command} <-
           Loom.Workflow.decision(
             snap,
             step.id,
             "decide-#{n}",
             Enum.random([:approve, :approve, :reject]),
             "r"
           ) do
      result = Loom.decide_gate(state.i, state.ctx, command)

      decisions =
        if match?({:ok, _}, result),
          do: [{command, result} | state.decisions],
          else: state.decisions

      {result, %{state | decisions: decisions}}
    else
      _ -> {:skip, state}
    end
  end

  defp run_action(:redecide, %{decisions: []} = state, _), do: {:skip, state}

  defp run_action(:redecide, state, _) do
    {command, first} = Enum.random(state.decisions)
    result = Loom.decide_gate(state.i, state.ctx, command)

    unless result == first do
      fail!(
        state,
        "repeating gate decision #{command.command_id} returned #{inspect(result)}, " <>
          "first #{inspect(first)}"
      )
    end

    {result, state}
  end

  defp run_action(:signal, state, n) do
    case waiting(state, &(&1.status == :waiting_signal)) do
      {:ok, snap, step} ->
        result =
          Loom.signal(state.i, state.ctx, %{
            schema_version: 1,
            command_id: "signal-#{n}",
            workflow_id: snap.workflow_id,
            expected_revision: snap.revision,
            step_id: step.id,
            signal_name: "go",
            value: n
          })

        {result, state}

      _ ->
        {:skip, state}
    end
  end

  # A message to any run, live or not: a finished run refuses it.
  defp run_action(:message, state, n) do
    case Map.keys(state.runs) do
      [] ->
        {:skip, state}

      runs ->
        run = Enum.random(runs)
        id = "msg-#{n}"
        value = %{"n" => n}

        result =
          Loom.send_message(state.i, state.ctx, %{workflow_id: run, message_id: id, value: value})

        messages =
          if match?({:ok, _}, result),
            do: Map.put(state.messages, id, {run, value}),
            else: state.messages

        {result, %{state | messages: messages}}
    end
  end

  defp run_action(:answer, state, n) do
    questions = for snap <- snapshots(state), q <- snap.questions, do: {snap, q}

    case questions do
      [] ->
        {:skip, state}

      _ ->
        {snap, q} = Enum.random(questions)
        # Sometimes an answer the question's schema refuses.
        answer = Enum.random([%{"ok" => n}, %{"ok" => n}, %{"other" => n}])

        result =
          Loom.answer(state.i, state.ctx, %{
            command_id: "answer-#{n}",
            workflow_id: snap.workflow_id,
            step_id: q.step_id,
            key: q.key,
            answer: answer
          })

        case {answer, result} do
          {%{"other" => _}, {:ok, _}} ->
            fail!(state, "#{snap.workflow_id} accepted #{inspect(answer)} against its schema")

          _ ->
            :ok
        end

        {result, state}
    end
  end

  # A remote worker: claims a pending attempt, or carries on with a claim it
  # holds. It may start and complete at once, report a failure, or leave the
  # claim open (to finish later, or let its lease lapse). A rival claim on a
  # claimed attempt must be refused.
  defp run_action(:worker, state, n) do
    offered_while_paused(state)
    held = Map.to_list(state.claims)

    if held != [] and :rand.uniform(3) == 1 do
      {attempt, claim} = Enum.random(held)
      state = %{state | claims: Map.delete(state.claims, attempt)}
      {finish(state, claim, n), state}
    else
      build = Enum.random([:null, "b1", "b2"])

      case pending(state, build) do
        [] ->
          {:skip, state}

        found ->
          # Now and then a worker of another build tries it.
          claimer = if :rand.uniform(4) == 1, do: Enum.random([:null, "b1", "b2"]), else: build
          claim(state, Enum.random(found), n, claimer)
      end
    end
  end

  defp run_action(:cancel, state, n) do
    case live(state) do
      {:ok, snap} ->
        result =
          Loom.cancel(state.i, state.ctx, Loom.Workflow.cancellation(snap, "cancel-#{n}", "fuzz"))

        {result, cancelled(state, snap.workflow_id, result)}

      _ ->
        {:skip, state}
    end
  end

  defp run_action(:pause, state, n) do
    case live(state) do
      {:ok, snap} ->
        {Loom.pause(state.i, state.ctx, %{
           schema_version: 1,
           command_id: "pause-#{n}",
           workflow_id: snap.workflow_id,
           reason: "fuzz"
         }), state}

      _ ->
        {:skip, state}
    end
  end

  defp run_action(:unpause, state, n) do
    case snapshots(state) |> Enum.filter(&(&1.status == :paused)) do
      [] ->
        {:skip, state}

      paused ->
        snap = Enum.random(paused)

        {Loom.unpause(state.i, state.ctx, %{
           schema_version: 1,
           command_id: "unpause-#{n}",
           workflow_id: snap.workflow_id,
           reason: "fuzz"
         }), state}
    end
  end

  defp run_action(:rewind, state, n) do
    case snapshots(state)
         |> Enum.filter(&(&1.status in @terminal and &1.name != "fuzz-trigger")) do
      [] ->
        {:skip, state}

      done ->
        snap = Enum.random(done)
        step = Enum.random(snap.steps)
        {command, corrections} = again_command(state, snap, step, "rewind-#{n}")
        result = Loom.rewind(state.i, state.ctx, command)
        {result, again(state, result, snap.workflow_id, corrections)}
    end
  end

  defp run_action(:fork, state, n) do
    case live(state) do
      {:ok, snap} ->
        step = Enum.random(snap.steps)
        {command, corrections} = again_command(state, snap, step, "fork-#{n}")
        result = Loom.fork(state.i, state.ctx, command)
        {result, again(state, result, snap.workflow_id, corrections)}

      _ ->
        {:skip, state}
    end
  end

  defp run_action(:move_timer, state, n) do
    case waiting(state, &(&1.status in [:sleeping, :waiting_signal])) do
      {:ok, snap, step} ->
        :ets.insert(state.ledger, {{:moved, snap.workflow_id}})

        {Loom.reschedule_timer(state.i, state.ctx, %{
           schema_version: 1,
           command_id: "timer-#{n}",
           workflow_id: snap.workflow_id,
           step_id: step.id,
           delay_ms: Enum.random([0, 100, 2_000, 60_000]),
           reason: "fuzz"
         }), state}

      _ ->
        {:skip, state}
    end
  end

  defp run_action(:breakpoint, state, n) do
    case live(state) do
      {:ok, snap} ->
        ids = for s <- snap.steps, s.kind == :operation, do: s.id
        stops = Enum.take_random(ids, Enum.random(0..length(ids)))

        {Loom.set_breakpoints(state.i, state.ctx, %{
           command_id: "bp-#{n}",
           workflow_id: snap.workflow_id,
           breakpoints:
             Enum.map(stops, fn id ->
               if Enum.random([true, false]),
                 do: %{step_id: id},
                 else: %{step_id: id, key_prefix: "charge-"}
             end)
         }), state}

      _ ->
        {:skip, state}
    end
  end

  defp run_action(:resolve, state, n) do
    case waiting(state, &(&1.status in [:sleeping, :waiting_signal])) do
      {:ok, snap, step} ->
        outcome = Enum.random([:completed, :skipped])

        {Loom.resolve_step(
           state.i,
           state.ctx,
           Map.merge(
             %{
               schema_version: 1,
               command_id: "resolve-#{n}",
               workflow_id: snap.workflow_id,
               step_id: step.id,
               outcome: outcome,
               reason: "fuzz"
             },
             if(outcome == :completed, do: %{output: %{"resolved" => n}}, else: %{})
           )
         ), state}

      _ ->
        {:skip, state}
    end
  end

  defp run_action(:resume, state, n) do
    case snapshots(state) |> Enum.filter(&(&1.status == :suspended)) do
      [] ->
        {:skip, state}

      suspended ->
        snap = Enum.random(suspended)
        {Loom.resume(state.i, state.ctx, Loom.Workflow.resumption(snap, "resume-#{n}")), state}
    end
  end

  defp run_action(:fault, state, _n) do
    case live(state) do
      {:ok, snap} ->
        steps = Enum.filter(snap.steps, &(&1.kind == :operation))

        fault =
          case steps do
            [] ->
              nil

            _ ->
              step = Enum.random(steps)

              Enum.random([
                %{
                  kind: :crash,
                  key:
                    Enum.random(
                      ["charge-#{Enum.random(1..3)}", "charge-#{Enum.random(1..3)}"] ++
                        ["op-#{Enum.random(1..4)}/#{Enum.random(0..3)}"]
                    ),
                  at: Enum.random([:before_call, :after_call, :after_commit]),
                  workflow_id: snap.workflow_id,
                  step: step.id
                },
                %{
                  kind: :outcome,
                  step: step.id,
                  workflow_id: snap.workflow_id,
                  outcome: Enum.random([:uncertain, :failed])
                }
              ])
          end

        if fault,
          do: {Loom.Testing.inject_fault(state.i, fault), state},
          else: {:skip, state}

      _ ->
        {:skip, state}
    end
  end

  defp run_action(:clear_cache, state, _) do
    {Loom.clear_step_cache(state.i, state.ctx, "step:lookup@1"), state}
  end

  # Complete a waitpoint token some agent handed out (its run may be waiting
  # for it, or long past it).
  defp run_action(:waitpoint, state, n) do
    case :ets.match_object(state.ledger, {{:token, :_, :_, :_}}) do
      [] ->
        {:skip, state}

      tokens ->
        {{_, _, _, token}} = Enum.random(tokens)
        {complete_waitpoint(state, token, "wp-#{n}"), state}
    end
  end

  # Ask an agent waiting for a request; its answer must echo the question.
  defp run_action(:request, state, n) do
    case waiting(state, &(yield_of(&1)[:signal_name] == "req")) do
      {:ok, snap, step} -> {request(state, snap, step, "req-#{n}", %{"q" => n}, 2_000), state}
      _ -> {:skip, state}
    end
  end

  # An event about one account, for agents waiting on one.
  defp run_action(:agent_event, state, n) do
    sent = :ets.match_object(state.ledger, {{:agent_event, :_}, :_})

    # Sometimes an event already sent, as a webhook delivered again.
    case {sent, :rand.uniform(3)} do
      {[_ | _], 1} ->
        {{:agent_event, id}, %{"account" => account}} = Enum.random(Enum.sort(sent))
        {agent_event(state, id, account), state}

      _ ->
        {agent_event(state, "agent-evt-#{n}", Enum.random(["a1", "a2"])), state}
    end
  end

  # Cancel the runs of one submission (and its rewinds and forks) by their
  # `cancel_on` event. A run that has not ended when the publish returns is being
  # cancelled, or is once that is possible: it never completes long after.
  defp run_action(:stop_event, state, n) do
    case Enum.sort(:ets.match_object(state.ledger, {{:stop, :_}, :_})) do
      [] ->
        {:skip, state}

      stops ->
        {_, stop} = Enum.random(stops)

        result =
          Loom.publish_event(state.i, state.ctx, %{
            event_id: "stop-evt-#{n}",
            type: "fuzz.stop",
            payload: %{"stop" => stop}
          })

        at = System.system_time(:millisecond)

        for {{:stop, run}, ^stop} <- stops,
            match?({:ok, _}, result),
            {:ok, snap} = Reads.get(state.i, state.ctx, run),
            snap.status not in @terminal,
            do: :ets.insert_new(state.ledger, {{:stopped, run}, at, snap.status})

        state =
          case result do
            {:ok, %{cancelled: runs}} -> Enum.reduce(runs, state, &cancelled(&2, &1, {:ok, nil}))
            _ -> state
          end

        {result, state}
    end
  end

  # An operator acting on many runs at once: a search-selected batch of any
  # operation, or exact reviewed targets to cancel or retry.
  defp run_action(:bulk, state, n) do
    case Enum.random([:select, :select, :select, :cancel, :retry]) do
      :select ->
        operation = Enum.random([:cancel, :pause, :unpause, :resume, :retry, :rewind, :message])
        # Never the trigger's runs: each event must stay in exactly one run.
        names = if operation == :rewind, do: ["fuzz-shared"], else: ["fuzz-shared", "fuzz-child"]
        selection = %{name: Enum.random(names)}

        selection =
          if :rand.uniform(2) == 1,
            do:
              Map.put(
                selection,
                :status,
                Enum.random([:running, :paused, :suspended, :completed, :failed])
              ),
            else: selection

        extra =
          case operation do
            :message -> %{value: %{"n" => n}}
            :rewind -> %{journal: Enum.random([:reuse, :fresh])}
            _ -> %{}
          end

        command =
          Map.merge(
            %{
              schema_version: 1,
              command_id: "bulk-#{n}",
              reason: "fuzz",
              operation: operation,
              selection: selection,
              limit: Enum.random(1..4)
            },
            extra
          )

        bulk_done(state, operation, command, fn ->
          Loom.bulk_select(state.i, state.ctx, command)
        end)

      :cancel ->
        case Enum.take_random(live_snaps(state), Enum.random(1..3)) do
          [] ->
            {:skip, state}

          snaps ->
            command = Loom.Workflow.bulk_cancellation(snaps, "bulk-#{n}", "fuzz")

            bulk_done(state, :cancel, command, fn ->
              Loom.bulk_cancel(state.i, state.ctx, command)
            end)
        end

      :retry ->
        eligible =
          for snap <- snapshots(state),
              snap.status == :suspended,
              snap.continuation.retry.eligible,
              do: snap

        case Enum.take_random(eligible, Enum.random(1..3)) do
          [] ->
            {:skip, state}

          snaps ->
            command = Loom.Workflow.bulk_retry(snaps, "bulk-#{n}", "fuzz")

            bulk_done(state, :retry, command, fn ->
              Loom.bulk_retry(state.i, state.ctx, command)
            end)
        end
    end
  end

  # Schedule a suspended run's verified retry a little later, or cancel one
  # already scheduled.
  defp run_action(:schedule_retry, state, n) do
    suspended = for snap <- snapshots(state), snap.status == :suspended, do: snap
    scheduled = Enum.filter(suspended, &(&1.continuation.retry_schedule.status == :scheduled))
    eligible = Enum.filter(suspended, & &1.continuation.retry.eligible)

    cond do
      scheduled != [] and :rand.uniform(3) == 1 ->
        snap = Enum.random(scheduled)

        {Loom.cancel_retry(state.i, state.ctx, Loom.Workflow.cancel_retry(snap, "unretry-#{n}")),
         state}

      eligible != [] ->
        snap = Enum.random(eligible)
        %{step_id: step, attempt_id: attempt} = snap.continuation.retry
        at = System.system_time(:millisecond) + Enum.random([0, 200, 1_500])

        {Loom.schedule_retry(
           state.i,
           state.ctx,
           Loom.Workflow.schedule_retry(snap, step, attempt, "retry-at-#{n}", at)
         ), state}

      true ->
        {:skip, state}
    end
  end

  # Ask that an uncertain effect of a suspended run be cancelled (only remote
  # attempts support it; others refuse).
  defp run_action(:cancel_effect, state, n) do
    candidates =
      for snap <- snapshots(state),
          snap.status == :suspended,
          step <- snap.steps,
          Enum.any?(step.attempts, &(&1.status == :uncertain)),
          do: {snap, step}

    case if(candidates == [], do: :none, else: Enum.random(candidates)) do
      {snap, step} ->
        attempt = Enum.find(step.attempts, &(&1.status == :uncertain))

        {Loom.cancel_effect(
           state.i,
           state.ctx,
           Loom.Workflow.effect_cancellation(snap, step.id, attempt.attempt_id, "stop-#{n}")
         ), state}

      _ ->
        {:skip, state}
    end
  end

  # Set or delete a metadata key of any run; a finished run refuses.
  # Durable memory from outside a run: page through the agents' notes (a
  # random prefix and page size), and now and then delete a listed note.
  defp run_action(:memory, state, _n) do
    prefix =
      case Map.keys(state.runs) do
        [] -> "note/"
        runs -> Enum.random(["note/", "note/#{Enum.random(runs)}/", "scratch/"])
      end

    listed = list_memory(state, prefix, Enum.random(1..5))

    notes = for %{"key" => "note/" <> _ = key} <- listed, do: key

    if notes != [] and :rand.uniform(3) == 1 do
      key = Enum.random(notes)
      # Before the call: a reply lost to a fault still deleted it.
      :ets.insert(state.ledger, {{:mem_deleted, key}})
      result = Loom.delete_memory(state.i, state.ctx, "fuzz", key)

      with {:ok, _} <- result,
           {:ok, %{revision: r}} when r != 0 <- Loom.get_memory(state.i, state.ctx, "fuzz", key),
           do: fail!(state, "deleted #{key} still has revision #{r}")

      {result, state}
    else
      {{:ok, %{listed: length(listed)}}, state}
    end
  end

  # Correct the settled usage of an attempt of a finished or suspended run. An
  # exact repeat returns the receipt; the same command id with another total,
  # or a command built before the run changed, is refused. The attempt then
  # shows the new total and keeps the original.
  defp run_action(:correct_usage, state, n) do
    found =
      for snap <- snapshots(state),
          snap.status in [:suspended | @terminal],
          step <- snap.steps,
          Map.get(step, :reused) != true,
          a <- step.attempts,
          budget = Map.get(a, :budget, %{}),
          budget[:reason] == :admitted and is_integer(budget[:usage_microunits]),
          do: {snap, step, a}

    case found do
      [] ->
        {:skip, state}

      found ->
        {snap, step, a} = Enum.random(found)
        used = Enum.random(0..3)
        before = a.budget[:correction_count] || 0

        {:ok, command} =
          Loom.Workflow.usage_correction(
            snap,
            step.id,
            a.attempt_id,
            "correct-#{n}",
            used,
            "fix-#{n}",
            "fuzz"
          )

        result = Loom.correct_usage(state.i, state.ctx, command)
        where = "correcting #{a.attempt_id} of #{snap.workflow_id}/#{step.id}"

        with {:ok, reply} <- result do
          unless reply.usage_microunits == used and reply.correction_count == before + 1,
            do: fail!(state, "#{where} to #{used} (#{before} before) replied #{inspect(reply)}")

          again = Loom.correct_usage(state.i, state.ctx, command)

          unless again == result,
            do: fail!(state, "#{where}: the repeat gave #{inspect(again)}")

          changed = %{command | usage_microunits: used + 1}

          case Loom.correct_usage(state.i, state.ctx, changed) do
            {:error, %{code: :idempotency_conflict}} -> :ok
            other -> fail!(state, "#{where}: a changed repeat gave #{inspect(other)}")
          end

          stale = %{command | command_id: "correct-#{n}-stale", receipt_ref: "fix-#{n}-stale"}

          case Loom.correct_usage(state.i, state.ctx, stale) do
            {:error, %{code: code}} when code in [:stale_revision, :stale_usage] -> :ok
            other -> fail!(state, "#{where}: a stale correction gave #{inspect(other)}")
          end

          {:ok, now} =
            Reads.read(fn ->
              Loom.attempt(state.i, state.ctx, snap.workflow_id, step.id, a.attempt_id)
            end)

          original = a.budget[:original_usage_microunits] || a.budget.usage_microunits

          unless now.budget.usage_microunits == used and now.budget.correction_count == before + 1 and
                   now.budget.original_usage_microunits == original,
                 do: fail!(state, "#{where} to #{used}: the attempt shows #{inspect(now.budget)}")
        end

        {result, state}
    end
  end

  # Ask a run about its state, as a person or agent watching it does. A run
  # with an attempt started on a worker the tester holds gets an answer from
  # that worker (its attempt and the query's args), or `unknown_query` for a
  # name it does not know; any other run has no code to ask.
  defp run_action(:query, state, n) do
    started =
      for {attempt, command} <- state.claims,
          :ets.lookup(state.ledger, {:started, attempt}) == [
            {{:started, attempt}, command.claim_id}
          ],
          do: command

    # No started attempt held: claim and start one, as a worker does.
    {started, state} =
      if started == [], do: claim_for_query(state, n), else: {started, state}

    target =
      case {started, Map.keys(state.runs)} do
        {[], []} ->
          nil

        {[], runs} ->
          Enum.random(runs)

        {held, runs} ->
          if :rand.uniform(5) == 1, do: Enum.random(runs), else: Enum.random(held).workflow_id
      end

    if target do
      # A live worker heartbeats: its lease is current when the query comes.
      held =
        for c <- started,
            c.workflow_id == target,
            match?({:ok, _}, Loom.Workers.heartbeat(state.i, state.ctx, c)),
            do: c

      {query_round(state, target, held, n), state}
    else
      {:skip, state}
    end
  end

  defp run_action(:metadata, state, n) do
    case Map.keys(state.runs) do
      [] ->
        {:skip, state}

      runs ->
        run = Enum.random(runs)
        key = "k#{Enum.random(1..3)}"

        update =
          if :rand.uniform(3) == 1,
            do: %{op: "delete", key: key},
            else: %{op: "set", key: key, value: %{"n" => n}}

        result =
          Loom.update_metadata(state.i, state.ctx, %{workflow_id: run, updates: [update]})

        metadata =
          case {result, update} do
            {{:ok, _}, %{op: "set", value: value}} ->
              Map.update(state.metadata, run, %{key => value}, &Map.put(&1, key, value))

            {{:ok, _}, _} ->
              Map.update(state.metadata, run, %{}, &Map.delete(&1, key))

            _ ->
              state.metadata
          end

        {result, %{state | metadata: metadata}}
    end
  end

  # The instance budget: unlimited, tight or roomy (a work attempt reserves 2).
  defp run_action(:budget, state, n) do
    {:ok, current} = Loom.budget(state.i, state.ctx)
    limit = Enum.random([nil, 6, 20, 400])

    result =
      Loom.set_budget(
        state.i,
        state.ctx,
        Loom.Budget.change(current, "budget-#{n}", limit, "fuzz")
      )

    budgets =
      if match?({:ok, _}, result),
        do: MapSet.put(state.budgets, limit || :null),
        else: state.budgets

    {result, %{state | budgets: budgets}}
  end

  # The local worker ceiling; zero pauses new starts.
  defp run_action(:capacity, state, n) do
    {:ok, current} = Loom.capacity(state.i, state.ctx)

    {Loom.set_capacity(state.i, state.ctx, %{
       schema_version: 1,
       command_id: "capacity-#{n}",
       expected_revision: current.revision,
       max_workers: Enum.random([0, 1, 2, 8]),
       reason: "fuzz"
     }), state}
  end

  # The outstanding-operation ceiling; zero closes new admissions.
  defp run_action(:outstanding, state, n) do
    {:ok, current} = Loom.outstanding_capacity(state.i, state.ctx)
    limit = Enum.random([0, 1, 3, :null])

    result =
      Loom.set_outstanding_capacity(state.i, state.ctx, %{
        schema_version: 1,
        command_id: "outstanding-#{n}",
        expected_revision: current.revision,
        max_outstanding: limit,
        reason: "fuzz"
      })

    outstanding =
      if match?({:ok, _}, result),
        do: MapSet.put(state.outstanding, limit),
        else: state.outstanding

    {result, %{state | outstanding: outstanding}}
  end

  # Several submissions in one call, each handled as submit/3 would: new runs,
  # one submitted before (its original run) and sometimes an invalid one,
  # rejected without affecting the others.
  defp run_action(:submit_many, state, n) do
    fresh =
      for k <- 1..Enum.random(1..3) do
        d = definition(n)
        input = %{"account" => Enum.random(["a1", "a2"])}
        {:ok, gate} = Reads.definition_pause(state.i, state.ctx, d.name)

        command =
          Loom.Workflow.submission(d, "subm-#{n}-#{k}", "run-#{n}-#{k}", input, submit_options(n))

        {:fresh, command, d, input, gate}
      end

    again =
      if state.submissions != [] and :rand.uniform(2) == 1,
        do: [{:again, Enum.random(state.submissions)}],
        else: []

    bad =
      if :rand.uniform(3) == 1,
        do: [{:bad, %{schema_version: 1, command_id: "subm-#{n}-bad"}}],
        else: []

    items = Enum.shuffle(fresh ++ again ++ bad)

    commands =
      Enum.map(items, fn
        {:fresh, command, _, _, _} -> command
        {:again, {command, _}} -> command
        {:bad, command} -> command
      end)

    {:ok, setting} = Reads.worker_build(state.i, state.ctx)
    result = Loom.submit_many(state.i, state.ctx, commands)

    case result do
      {:ok, %{runs: rows}} when length(rows) == length(items) ->
        state =
          items
          |> Enum.zip(rows)
          |> Enum.reduce(state, fn {item, row}, state ->
            submitted_item(state, item, row, setting)
          end)

        {result, state}

      _ ->
        fail!(state, "submit_many of #{length(items)} returned #{inspect(result)}")
    end
  end

  # A message to the run started under a key, starting one when the key has no
  # active run: a key's runs never overlap and their generations count up.
  defp run_action(:message_start, state, n) do
    key = Enum.random(["mk-1", "mk-2"])
    d = definition(n)
    input = %{"account" => Enum.random(["a1", "a2"])}
    id = "msg-#{n}"
    value = %{"n" => n}

    command = %{
      key: key,
      message_id: id,
      value: value,
      submission: Loom.Workflow.submission(d, "ms-#{n}", "ms-run-#{n}", input)
    }

    before = state.message_keys[key]
    result = Loom.message_with_start(state.i, state.ctx, command)

    case result do
      {:ok, %{workflow_id: run, generation: g, started: started}} ->
        # A run that finished before its message arrived moves the key on, so a
        # start may skip generations. After an error the key is unknown.
        ok =
          case {before, started} do
            {nil, true} -> g >= 1
            {nil, false} -> false
            {:unknown, _} -> g >= 1
            {%{run: prev, generation: pg}, true} -> g > pg and ended?(state, prev)
            {%{run: prev, generation: pg}, false} -> run == prev and g == pg
          end

        unless ok,
          do:
            fail!(
              state,
              "message_with_start #{key} returned #{inspect(result)}; the key had #{inspect(before)} " <>
                "(#{is_map(before) && describe_run(state, before.run)})"
            )

        state =
          if started do
            :ets.insert(state.ledger, {{:account, run}, input["account"]})

            %{
              state
              | runs: Map.put(state.runs, run, true),
                defs: Map.put(state.defs, run, d)
            }
          else
            state
          end

        {result,
         %{
           state
           | messages: Map.put(state.messages, id, {run, value}),
             message_keys: Map.put(state.message_keys, key, %{run: run, generation: g})
         }}

      # It may have started a run before it failed (to message it).
      _ ->
        {result, put_in(state.message_keys[key], :unknown)}
    end
  end

  # One manual occurrence of a schedule, paused or not; the same command again
  # returns the same receipt.
  defp run_action(:trigger_schedule, state, n) do
    case Map.keys(state.schedules) do
      [] ->
        {:skip, state}

      ids ->
        id = Enum.random(ids)
        {:ok, snap} = Reads.schedule(state.i, state.ctx, id)
        command = Loom.Schedule.trigger(snap, "trigger-#{n}", "fuzz")

        case Loom.trigger_schedule(state.i, state.ctx, command) do
          {:ok, receipt} = result ->
            again = Loom.trigger_schedule(state.i, state.ctx, command)

            unless again == result,
              do:
                fail!(
                  state,
                  "trigger #{id} again returned #{inspect(again)}, first #{inspect(result)}"
                )

            {result, %{state | manual: [{id, receipt} | state.manual]}}

          other ->
            {other, state}
        end
    end
  end

  # Run a past range of a schedule's slots again, as backfill occurrences.
  defp run_action(:backfill, state, n) do
    case Map.to_list(state.schedules) do
      list when list == [] or rem(n, 3) == 0 ->
        past_schedule(state, n)

      list ->
        {id, schedule} = Enum.random(list)
        now = System.system_time(:millisecond)

        # A past range, usually over slots already due.
        {from, until} =
          case schedule.slots do
            {:once, at} ->
              {at - Enum.random(0..500), at + Enum.random(1..500)}

            {:interval, start, interval} ->
              k = Enum.random(0..max(0, div(now - start, interval)))
              from = start + k * interval + Enum.random(-300..300)
              {from, from + Enum.random(1..3) * interval}
          end

        until = min(now, until)
        from = min(from, until - 1)
        expected = slots(schedule.slots, from, until)
        {:ok, snap} = Reads.schedule(state.i, state.ctx, id)
        command = Loom.Schedule.backfill(snap, "backfill-#{n}", from, until, "fuzz")
        result = Loom.backfill_schedule(state.i, state.ctx, command)

        case result do
          {:ok, receipt} ->
            unless receipt.slots == length(expected) and
                     receipt.first_slot_unix_ms == hd(expected) and
                     receipt.last_slot_unix_ms == List.last(expected),
                   do:
                     fail!(
                       state,
                       "backfill #{id} [#{from}, #{until}) returned #{inspect(receipt)}, slots #{inspect(expected)}"
                     )

            {result, %{state | backfills: [{id, command.command_id, expected} | state.backfills]}}

          {:error, %{code: :backfill_empty}} ->
            unless expected == [],
              do:
                fail!(
                  state,
                  "backfill #{id} [#{from}, #{until}) found no slots, expected #{inspect(expected)}"
                )

            {result, state}

          {:error, %{code: code}} when code in [:backfill_in_future, :backfill_too_large] ->
            fail!(
              state,
              "backfill #{id} [#{from}, #{until}) <= now #{now} returned #{inspect(result)}"
            )

          _ ->
            {result, state}
        end
    end
  end

  defp run_action(:tick, state, _) do
    Process.sleep(Enum.random([20, 80, 250]))
    {:skip, state}
  end

  defp run_action(:restart, state, _) do
    :ok = stop_supervised(:loom)
    {{:ok, :restarted}, %{state | i: start(state.spec)}}
  end

  defp submit_options(n) do
    [
      {5, :delay_ms, fn -> Enum.random(50..1_500) end},
      {5, :ttl_ms, fn -> Enum.random(1_000..3_000) end},
      {3, :priority, fn -> Enum.random([:low, :normal, :high, :critical]) end},
      {5, :tags, fn -> ["fuzz", "t#{rem(n, 3)}"] end}
    ]
    |> Enum.filter(fn {one_in, _, _} -> :rand.uniform(one_in) == 1 end)
    |> Enum.map(fn {_, key, value} -> {key, value.()} end)
  end

  defp pinned(state, setting, {:ok, %{workflow_id: run}}) do
    {:ok, snap} = Reads.get(state.i, state.ctx, run)

    allowed =
      case setting.ramp do
        %{build: ramp} -> [setting.current, ramp]
        _ -> [setting.current]
      end

    unless snap.worker_build in allowed,
      do:
        fail!(
          state,
          "#{run} pinned to #{inspect(snap.worker_build)}; the setting allows #{inspect(allowed)}"
        )
  end

  defp pinned(_, _, _), do: :ok

  defp ramp_builds(%{ramp: %{build: build}}), do: [build]
  defp ramp_builds(_), do: []

  # Fold a publish reply into what each trigger took: a run, once known, never changes.
  defp taken(state, runs, taken) do
    Enum.reduce(runs, taken, fn
      %{status: :accepted, trigger_id: t, workflow_id: run}, acc ->
        case acc[t] do
          old when old in [nil, :batched] -> Map.put(acc, t, run)
          ^run -> acc
          old -> fail!(state, "trigger #{t} reported run #{run}, earlier #{old}")
        end

      %{status: :batched, trigger_id: t}, acc ->
        Map.put_new(acc, t, :batched)

      _, acc ->
        acc
    end)
  end

  defp publish(state, id, payload),
    do:
      Loom.publish_event(state.i, state.ctx, %{event_id: id, type: "fuzz.event", payload: payload})

  # A plain trigger for gold events, and one that batches every event per account.
  defp triggers(state) do
    d =
      new("fuzz-trigger")
      |> Loom.Workflow.operation("record", "record", "1", input: %{})
      |> Loom.Workflow.operation("after", "work", "1",
        input: %{"name" => "after", "fail" => 0},
        dependencies: ["record"]
      )

    {:ok, _} =
      Loom.create_event_trigger(
        state.i,
        state.ctx,
        Loom.EventTrigger.create(d, "t-gold", "trigger-gold", "fuzz.event",
          filter: [Loom.EventTrigger.filter(["tier"], "gold")],
          reason: "fuzz"
        )
      )

    {:ok, _} =
      Loom.create_event_trigger(
        state.i,
        state.ctx,
        Loom.EventTrigger.create(d, "t-batch", "trigger-batch", "fuzz.event",
          batch: %{max_size: 3, timeout_ms: 1_000, key: ["account"]},
          reason: "fuzz"
        )
      )
  end

  # What the triggered runs recorded, once every event a batch took is in one
  # (a batch opened late in the seed may still be starting), or at the deadline.
  defp recorded_events(state, deadline) do
    recorded =
      Map.new(:ets.match_object(state.ledger, {{:event_run, :_}, :_}), fn {{_, run}, input} ->
        {run, input}
      end)

    ids = for {_, %{"events" => events}} <- recorded, e <- events, into: MapSet.new(), do: e["id"]

    waiting =
      for {id, %{taken: %{"t-batch" => _}}} <- state.events, not MapSet.member?(ids, id), do: id

    if waiting != [] and System.monotonic_time(:millisecond) < deadline do
      Process.sleep(100)
      recorded_events(state, deadline)
    else
      recorded
    end
  end

  # Every event a batch took is in exactly one batch run, with its account's
  # events only, never more than max_size; every run a publish reported for an
  # event (gold or batch, first delivery or again) got that event.
  defp check_events_delivered(state) do
    recorded = recorded_events(state, System.monotonic_time(:millisecond) + 10_000)
    batched = for {_, input} <- recorded, input["trigger_id"] == "t-batch", do: input

    for input <- batched do
      events = input["events"]
      key = input["batch"]["key"]

      unless length(events) in 1..3 and Enum.all?(events, &(&1["payload"]["account"] == key)),
        do: fail!(state, "a batch run got #{inspect(input)}")
    end

    counts = batched |> Enum.flat_map(& &1["events"]) |> Enum.frequencies_by(& &1["id"])

    taken = for {id, %{taken: %{"t-batch" => _}}} <- state.events, do: id
    twice = for id <- taken, Map.get(counts, id, 0) > 1, do: id
    missing = for id <- taken, Map.get(counts, id, 0) == 0, do: id

    # A batch run that never recorded (see never_recorded?/2) held up to 3 of them.
    state = if missing == [], do: state, else: discover(state)

    triggered =
      for run <- Map.keys(state.runs),
          match?({:ok, %{name: "fuzz-trigger"}}, Reads.get(state.i, state.ctx, run)),
          do: run

    unrecorded = Enum.count(triggered, &(recorded[&1] == nil and never_recorded?(state, &1)))

    if twice != [] or length(missing) > 3 * unrecorded do
      fail!(
        state,
        "events #{inspect(twice)} are in several batch runs, #{inspect(missing)} in none " <>
          "(#{unrecorded} triggered runs never recorded)" <>
          Enum.map_join(triggered, fn run ->
            "\n  #{run}: #{inspect(recorded[run])} #{describe_run(state, run)}"
          end)
      )
    end

    for {id, %{taken: taken}} <- state.events, {trigger, run} <- taken, is_binary(run) do
      ids =
        case recorded[run] do
          %{"event" => %{"id" => one}} -> [one]
          %{"events" => events} -> Enum.map(events, & &1["id"])
          nil -> []
        end

      unless id in ids or (recorded[run] == nil and never_recorded?(state, run)),
        do:
          fail!(
            state,
            "#{trigger} reported run #{run} for event #{id}, which recorded " <>
              "#{inspect(recorded[run])}: #{describe_run(state, run)}"
          )
    end
  end

  # A triggered run that ended (cancelled, failed: a denied admission under
  # admission_policy :fail, an operator) before its record step completed got
  # its events but never recorded them.
  defp never_recorded?(state, run) do
    case Reads.get(state.i, state.ctx, run) do
      {:ok, %{status: status, steps: steps}} when status in [:failed, :cancelled] ->
        not Enum.any?(steps, &(&1.id == "record" and &1.status == :completed))

      _ ->
        false
    end
  end

  defp describe_run(state, run) do
    case Reads.get(state.i, state.ctx, run) do
      {:ok, snap} ->
        steps = Enum.map(snap.steps, &{&1.id, &1.status, length(&1.attempts)})
        {:ok, %{events: events}} = Reads.events(state.i, state.ctx, run, limit: 100)

        "#{snap.status} (#{snap.name}) #{inspect(steps)} events=#{inspect(Enum.map(events, & &1.type))}"

      other ->
        inspect(other)
    end
  end

  # A paused definition refuses (reject) or holds (hold) a new run: held, it
  # has started no step.
  defp held(state, %{paused: true, mode: :reject}, result) do
    unless match?({:error, %{code: :definition_paused}}, result),
      do: fail!(state, "a rejecting paused definition accepted a run: #{inspect(result)}")
  end

  defp held(state, %{paused: true, mode: :hold}, {:ok, %{workflow_id: run}}) do
    {:ok, snap} = Reads.get(state.i, state.ctx, run)

    # A hold with max_hold_ms may already have expired (cancelled, unstarted).
    unless snap.status in [:held, :cancelled] and Enum.all?(snap.steps, &(&1.attempt_count == 0)),
      do: fail!(state, "a run submitted under a definition hold is #{snap.status}")
  end

  defp held(state, %{paused: true, mode: :hold}, result) do
    unless match?({:error, %{code: :definition_hold_full}}, result),
      do: fail!(state, "a held submission returned #{inspect(result)}")
  end

  defp held(_, _, _), do: :ok

  # A paused schedule that started 10 s ago: its past slots exist for backfills,
  # and it starts nothing by itself.
  defp past_schedule(state, n) do
    id = "past-#{n}"
    start = System.system_time(:millisecond) - 10_000
    interval = Enum.random(1_000..3_000)
    overlap = Enum.random([:allow, :forbid, :buffer_one, :cancel_other])

    command =
      Loom.Schedule.create(definition(n), id, "create-#{n}", %{},
        interval_ms: interval,
        start_at_unix_ms: start,
        overlap: overlap,
        misfire: :skip,
        misfire_grace_ms: 0,
        enabled: false,
        reason: "fuzz"
      )

    result = Loom.create_schedule(state.i, state.ctx, command)

    case result do
      {:ok, _} ->
        schedule = %{kind: overlap, slots: {:interval, start, interval}, enabled: false, until: 0}
        {result, put_in(state.schedules[id], schedule)}

      _ ->
        {result, state}
    end
  end

  # The slots of a schedule in [from, until): the one-off's time, or every
  # interval from the start.
  defp slots({:once, at}, from, until), do: if(at >= from and at < until, do: [at], else: [])

  defp slots({:interval, start, interval}, from, until) do
    first =
      if from > start,
        do: start + div(from - start + interval - 1, interval) * interval,
        else: start

    if first < until, do: Enum.to_list(first..(until - 1)//interval), else: []
  end

  defp ended?(state, run) do
    {:ok, snap} = Reads.get(state.i, state.ctx, run)
    snap.status in @terminal
  end

  # One row of submit_many, checked as submit/3 would answer the same command.
  defp submitted_item(state, item, row, setting) do
    command =
      case item do
        {:fresh, command, _, _, _} -> command
        {:again, {command, _}} -> command
        {:bad, command} -> command
      end

    unless row.command_id == command.command_id,
      do: fail!(state, "submit_many answered #{inspect(row)} for #{command.command_id}")

    case {item, row} do
      {{:fresh, command, d, input, gate}, %{status: :accepted, workflow_id: run}} ->
        held(state, gate, {:ok, %{workflow_id: run}})
        pinned(state, setting, {:ok, %{workflow_id: run}})

        # The same command through submit/3 names the same run.
        receipt =
          case Loom.submit(state.i, state.ctx, command) do
            {:ok, %{workflow_id: ^run} = receipt} ->
              receipt

            other ->
              fail!(
                state,
                "submit of #{command.command_id} after submit_many gave #{run}: #{inspect(other)}"
              )
          end

        :ets.insert(state.ledger, {{:account, run}, input["account"]})

        %{
          state
          | runs: Map.put(state.runs, run, true),
            defs: Map.put(state.defs, run, d),
            submissions: [{command, receipt} | state.submissions]
        }

      {{:fresh, _, _, _, gate}, %{status: :rejected, error: %{code: code} = error}}
      when is_atom(code) ->
        held(state, gate, {:error, error})
        state

      {{:again, {_, receipt}}, %{status: :accepted, workflow_id: run}}
      when run == receipt.workflow_id ->
        state

      {{:bad, _}, %{status: :rejected, error: %{code: code}}} when is_atom(code) ->
        state

      _ ->
        fail!(state, "submit_many answered #{inspect(row)} for #{inspect(item, limit: 8)}")
    end
  end

  defp live_snaps(state),
    do: Enum.reject(snapshots(state), &(&1.status in @terminal or &1.name == "fuzz-trigger"))

  # Drives a bulk command to completion (a pending batch continues when called
  # again with the same command) and folds its accepted items into the model.
  defp bulk_done(state, operation, command, call, tries \\ 20) do
    case call.() do
      {:ok, %{status: :pending}} when tries > 0 ->
        bulk_done(state, operation, command, call, tries - 1)

      {:ok, %{results: rows}} = result ->
        # A run the engine started itself (a schedule's, a spawned child) is
        # known once listed.
        state =
          if Enum.all?(rows, &Map.has_key?(state.runs, &1.workflow_id)),
            do: state,
            else: discover(state)

        for row <- rows, not Map.has_key?(state.runs, row.workflow_id) do
          fail!(
            state,
            "bulk #{command.command_id} acted on #{row.workflow_id}, outside the scope: " <>
              "#{inspect(command, limit: :infinity)} #{inspect(row)} #{describe_run(state, row.workflow_id)}"
          )
        end

        state =
          Enum.reduce(rows, state, fn
            %{status: :accepted, workflow_id: run} = row, state ->
              case operation do
                :cancel ->
                  cancelled(state, run, {:ok, row})

                :rewind ->
                  again(state, {:ok, %{workflow_id: row.receipt.workflow_id}}, run, [])

                :message ->
                  id =
                    get_in(row, [:receipt, :message_id]) ||
                      fail!(state, "bulk message row #{inspect(row)}")

                  %{state | messages: Map.put(state.messages, id, {run, command.value})}

                _ ->
                  state
              end

            %{status: status}, state when status in [:rejected, :withheld, :pending] ->
              state

            row, state ->
              fail!(state, "bulk #{command.command_id} row #{inspect(row)}")
          end)

        {result, state}

      other ->
        {other, state}
    end
  end

  defp yield_of(step) do
    case Map.get(step, :yield) do
      %{} = y -> y
      _ -> %{}
    end
  end

  defp complete_waitpoint(state, token, sent) do
    :ets.insert(state.ledger, {{:wp_sent, sent}, token})
    Loom.complete_waitpoint(state.i, token, %{"wp" => sent})
  end

  defp request(state, snap, step, id, value, timeout) do
    result =
      Loom.send_request(state.i, state.ctx, %{
        request_id: id,
        workflow_id: snap.workflow_id,
        step_id: step.id,
        name: "req",
        value: value,
        timeout_ms: timeout
      })

    with {:ok, %{response: response}} <- result,
         false <- response == %{"echo" => value} do
      fail!(state, "request #{id} to #{snap.workflow_id}/#{step.id} got #{inspect(response)}")
    end

    result
  end

  # Recorded before it is published, so a run it wakes always finds it.
  defp agent_event(state, id, account) do
    payload = %{"account" => account}
    :ets.insert(state.ledger, {{:agent_event, id}, payload})
    Loom.publish_event(state.i, state.ctx, %{event_id: id, type: "fuzz.agent", payload: payload})
  end

  # A rewind or fork command: random journal mode and, sometimes, a corrected
  # input for one operation step, which the new run's definition then carries.
  defp again_command(state, snap, step, id) do
    d = state.defs[snap.workflow_id]

    correctable =
      if d, do: for(s <- d.steps, s[:operation] in ["work", "lookup", "charge"], do: s), else: []

    corrections =
      if correctable != [] and Enum.random([true, false]) do
        s = Enum.random(correctable)

        input =
          case s.operation do
            "work" -> %{s.input | "fail" => 0}
            "lookup" -> %{s.input | "key" => Enum.random(1..3)}
            "charge" -> %{s.input | "calls" => Enum.random(1..3)}
          end

        [%{step_id: s.id, input: input}]
      else
        []
      end

    command =
      %{
        schema_version: 1,
        command_id: id,
        workflow_id: snap.workflow_id,
        step_id: step.id,
        journal: Enum.random([:reuse, :fresh])
      }
      |> then(&if corrections == [], do: &1, else: Map.put(&1, :step_inputs, corrections))

    {command, corrections}
  end

  defp again(state, {:ok, %{workflow_id: new}}, from, corrections) do
    account(state, from) && :ets.insert(state.ledger, {{:account, new}, account(state, from)})

    for {_, stop} <- :ets.lookup(state.ledger, {:stop, from}),
        do: :ets.insert(state.ledger, {{:stop, new}, stop})

    defs =
      case state.defs do
        %{^from => d} ->
          steps =
            Enum.map(d.steps, fn s ->
              case Enum.find(corrections, &(&1.step_id == s.id)) do
                nil -> s
                c -> %{s | input: c.input}
              end
            end)

          Map.put(state.defs, new, %{d | steps: steps})

        _ ->
          state.defs
      end

    %{
      state
      | runs: Map.put(state.runs, new, true),
        defs: defs,
        rewound: MapSet.put(state.rewound, from)
    }
  end

  defp again(state, _, _, _), do: state

  defp cancelled(state, run, {:ok, _}), do: %{state | cancelled: MapSet.put(state.cancelled, run)}
  defp cancelled(state, _, _), do: state

  ## Observation

  # Child, map item and compensation runs are runs too: find every run so the
  # actions and invariants cover them.
  defp discover(state), do: discover(state, "")

  defp discover(state, after_id) do
    case Reads.list(state.i, state.ctx, after_id: after_id, limit: 100) do
      {:ok, %{workflows: page, has_more: more}} ->
        runs = Enum.reduce(page, state.runs, &Map.put_new(&2, &1.workflow_id, true))
        state = %{state | runs: runs}
        if more, do: discover(state, List.last(page).workflow_id), else: state

      other ->
        fail!(state, "list returned #{inspect(other)}")
    end
  end

  defp snapshots(state) do
    for run <- Map.keys(state.runs) do
      case Reads.get(state.i, state.ctx, run) do
        {:ok, snap} -> snap
        other -> fail!(state, "get #{run} returned #{inspect(other)}")
      end
    end
  end

  defp live(state) do
    case Enum.reject(snapshots(state), &(&1.status in @terminal or &1.name == "fuzz-trigger")) do
      [] -> :none
      live -> {:ok, Enum.random(live)}
    end
  end

  defp waiting(state, pred) do
    candidates =
      for snap <- snapshots(state), step <- snap.steps, pred.(step), do: {snap, step}

    case candidates do
      [] ->
        :none

      _ ->
        {snap, step} = Enum.random(candidates)
        {:ok, snap, step}
    end
  end

  ## Durable memory

  # Every key of the tester's store under `prefix`, `limit` a page. Keys come
  # in order, each once, under the prefix, unexpired, with the value their
  # writer gave them.
  defp list_memory(state, prefix, limit) do
    now = System.system_time(:millisecond)

    listed =
      Stream.unfold("", fn
        nil ->
          nil

        cursor ->
          after_ = if cursor == "", do: [], else: [after: cursor]

          {:ok, page} =
            Reads.read(fn ->
              Loom.list_memory(
                state.i,
                state.ctx,
                "fuzz",
                [prefix: prefix, limit: limit] ++ after_
              )
            end)

          if page.entries == [] and page.next not in [nil, :null],
            do: fail!(state, "an empty memory page under #{prefix} has a next cursor")

          {page.entries, if(page.next in [nil, :null], do: nil, else: page.next)}
      end)
      |> Enum.take(500)
      |> List.flatten()

    keys = Enum.map(listed, & &1["key"])

    unless keys == Enum.sort(Enum.uniq(keys)) and
             Enum.all?(keys, &String.starts_with?(&1, prefix)),
           do: fail!(state, "memory under #{prefix} (#{limit} a page) listed #{inspect(keys)}")

    for e <- listed do
      expected =
        case String.split(e["key"], "/") do
          ["note", writer | _] -> %{"by" => writer}
          ["scratch" | _] -> %{"tmp" => true}
          _ -> :unknown
        end

      unless e["value"] == expected,
        do: fail!(state, "memory #{e["key"]} holds #{inspect(e["value"])}")

      expires = e["expires_at_unix_ms"]

      if is_integer(expires) and expires < now - 1_000,
        do: fail!(state, "memory #{e["key"]} expired at #{expires} is still listed at #{now}")
    end

    listed
  end

  ## Run queries

  # One query to `run`, answered (or now and then left unanswered) by the
  # worker holding the `held` attempts of it.
  defp query_round(state, run, held, n) do
    name = Enum.random(["status", "status", "nope"])
    args = %{"n" => n}
    timeout = Enum.random([400, 2_000])
    t0 = System.monotonic_time(:millisecond)

    task =
      Task.async(fn -> Loom.query(state.i, state.ctx, run, name, args, timeout_ms: timeout) end)

    answers =
      if held != [] and :rand.uniform(4) > 1,
        do: answer_queries(state, held, n, t0 + timeout),
        else: []

    result = Task.await(task, timeout + 10_000)
    check_query(state, run, name, args, timeout, t0, held, answers, result)
    result
  end

  defp claim_for_query(state, n) do
    found =
      for build <- [:null, "b1", "b2"],
          {run, attempt} <- pending(state, build),
          do: {run, attempt, build}

    with [_ | _] <- found,
         {run, attempt, build} = Enum.random(found),
         command = %{workflow_id: run, attempt_id: attempt, claim_id: "query-#{n}"},
         {:ok, _} <- Loom.Workers.claim(state.i, state.ctx, built(command, build)),
         {:ok, _} = start <- Loom.Workers.start(state.i, state.ctx, command) do
      :ets.insert(state.ledger, {{:claimed, attempt}, run, build})
      started(state, command, start)
      {[command], %{state | claims: Map.put(state.claims, attempt, command)}}
    else
      _ -> {[], state}
    end
  end

  # The worker side: long-poll for queries to the attempts it holds and answer
  # each. Every query offered is this action's own (earlier ones were all
  # answered or past their timeout) and names one of the polled attempts.
  defp answer_queries(state, held, n, deadline) do
    ids = Map.new(held, &{&1.attempt_id, &1})
    wait = max(0, min(deadline - System.monotonic_time(:millisecond), 1_500))

    poll = %{
      attempts: Enum.map(held, &Map.take(&1, [:workflow_id, :attempt_id, :claim_id])),
      wait_ms: wait
    }

    case Loom.Workers.queries(state.i, state.ctx, poll) do
      {:ok, %{queries: queries}} ->
        for q <- queries do
          unless q.args == %{"n" => n} and is_map_key(ids, q.attempt_id) and
                   q.workflow_id == ids[q.attempt_id].workflow_id,
                 do:
                   fail!(
                     state,
                     "a worker polling #{inspect(Map.keys(ids))} was offered #{inspect(q)}"
                   )

          reply =
            if q.name == "status",
              do: %{result: %{"attempt" => q.attempt_id, "args" => q.args}},
              else: %{error: "unknown_query"}

          answer =
            Map.merge(Map.take(ids[q.attempt_id], [:workflow_id, :attempt_id, :claim_id]), reply)
            |> Map.put(:query_id, q.query_id)

          result = Loom.Workers.query_answer(state.i, state.ctx, answer)
          {q, result, System.monotonic_time(:millisecond)}
        end

      # The lease lapsed, or the attempt ended: nothing to answer.
      {:error, %{code: code}} when code in [:forbidden, :unavailable] ->
        []

      other ->
        fail!(state, "polling queries for #{inspect(Map.keys(ids))} gave #{inspect(other)}")
    end
  end

  # What the asker got must match what the worker answered.
  defp check_query(state, run, name, args, timeout, t0, held, answers, result) do
    where = "query #{name} #{inspect(args)} to #{run}"
    accepted = for {q, {:ok, %{answered: true}}, at} <- answers, do: {q, at}

    case result do
      {:ok, %{result: got}} ->
        unless name == "status" and
                 Enum.any?(accepted, fn {q, _} ->
                   got == %{"attempt" => q.attempt_id, "args" => args}
                 end),
               do:
                 fail!(
                   state,
                   "#{where} got #{inspect(got)}; the worker answered #{inspect(answers)}"
                 )

      {:error, %{code: :unknown_query}} ->
        unless name == "nope" and accepted != [],
          do: fail!(state, "#{where} got unknown_query; the worker answered #{inspect(answers)}")

      {:error, %{code: :query_timeout}} ->
        # An answer accepted well before the timeout reaches the asker.
        for {_, at} <- accepted,
            at - t0 < timeout - 300,
            do: fail!(state, "#{where} timed out after #{timeout} ms; answered at #{at - t0} ms")

      {:error, %{code: :query_unavailable}} ->
        unless answers == [],
          do:
            fail!(
              state,
              "#{where} was unavailable, but a worker was offered it: #{inspect(answers)}"
            )

      {:error, %{code: code}} when code in [:query_limit_reached, :unavailable] ->
        :ok

      other ->
        fail!(state, "#{where} (held #{length(held)}) gave #{inspect(other)}")
    end
  end

  # Every query was answered or timed out, and its caller saw the reply:
  # nothing of it is kept.
  defp check_queries_kept(state) do
    store = :loom_services.store(:loom_instance.options(state.i))

    rows =
      case :loom_store.list(store, :capacity_controls) do
        {:ok, rows} -> rows
        rows when is_list(rows) -> rows
      end

    kept =
      for {:capacity_control, {kind, _} = id, _} <- rows,
          kind in [:run_query, :run_query_index],
          do: id

    unless kept == [], do: fail!(state, "queries still kept: #{inspect(kept)}")
  end

  ## Remote workers

  # Every attempt a worker may claim now, as {run, attempt_id}.
  defp pending(state, build) do
    for snap <- snapshots(state),
        snap.status not in @terminal,
        Enum.any?(snap.steps, &(&1.status == :running)),
        {:ok, %{attempts: attempts}} <-
          [Reads.pending(state.i, state.ctx, built(%{workflow_id: snap.workflow_id}, build))],
        a <- attempts do
      unless placed?(state, snap.workflow_id, build),
        do:
          fail!(
            state,
            "#{a.attempt_id} of #{snap.workflow_id} was offered to build #{inspect(build)}"
          )

      {snap.workflow_id, a.attempt_id}
    end
  end

  defp built(command, :null), do: command
  defp built(command, build), do: Map.put(command, :build_id, build)

  # Whether a worker of `build` may run the run's attempts: its pin, or for an
  # unpinned run the current build, is unset or that build.
  defp placed?(state, run, build) do
    {:ok, snap} = Reads.get(state.i, state.ctx, run)
    {:ok, setting} = Reads.worker_build(state.i, state.ctx)
    required = if snap.worker_build == :null, do: setting.current, else: snap.worker_build
    required == :null or required == build
  end

  # A paused run offers no remote attempt. Runs are read first: only an
  # unpause (an action, never concurrent) lets one offer again, while a
  # breakpoint may pause a run at any moment.
  defp offered_while_paused(state) do
    paused =
      for snap <- snapshots(state),
          snap.status == :paused,
          into: MapSet.new(),
          do: snap.workflow_id

    {:ok, %{attempts: found}} =
      Reads.discover(state.i, state.ctx, %{
        operations: [%{operation: "remote", version: "1"}],
        limit: 64
      })

    for a <- found,
        MapSet.member?(paused, a.workflow_id),
        do: fail!(state, "discovery offered #{a.attempt_id} of paused run #{a.workflow_id}")
  end

  defp claim(state, {run, attempt}, n, build) do
    command = %{workflow_id: run, attempt_id: attempt, claim_id: "claim-#{n}"}
    placed = placed?(state, run, build)

    case Loom.Workers.claim(state.i, state.ctx, built(command, build)) do
      {:error, %{code: :placement_mismatch}} = refused ->
        if placed, do: fail!(state, "build #{inspect(build)} was refused #{attempt} of #{run}")
        {refused, state}

      {:ok, reply} = result ->
        unless placed,
          do:
            fail!(state, "build #{inspect(build)} claimed #{attempt} of #{run}, pinned elsewhere")

        :ets.insert(state.ledger, {{:claimed, attempt}, run, build})

        # A lapsed claim its worker never started is offered again; a started
        # attempt never is.
        case :ets.lookup(state.ledger, {:started, attempt}) do
          [] -> :ok
          [{_, by}] -> fail!(state, "#{attempt} was claimed again after #{by} started it")
        end

        # The same claim again replays; another claim is refused.
        again = Loom.Workers.claim(state.i, state.ctx, built(command, build))

        unless again == {:ok, reply},
          do: fail!(state, "repeating claim #{attempt} gave #{inspect(again)}")

        rival =
          Loom.Workers.claim(
            state.i,
            state.ctx,
            built(%{command | claim_id: "rival-#{n}"}, build)
          )

        unless match?({:error, _}, rival),
          do: fail!(state, "a rival claim on #{attempt} gave #{inspect(rival)}")

        case :rand.uniform(4) do
          1 ->
            # Kept open, sometimes started: a started attempt answers queries.
            if :rand.uniform(2) == 1,
              do: started(state, command, Loom.Workers.start(state.i, state.ctx, command))

            {result, %{state | claims: Map.put(state.claims, attempt, command)}}

          _ ->
            {finish(state, command, n), state}
        end

      other ->
        {other, state}
    end
  end

  # Starts (once) and reports an outcome: mostly completed, sometimes a failure.
  # A worker back after its lease lapsed still reports: a start refused then
  # leaves the completion to be refused too, unless the attempt had started.
  defp finish(state, command, n) do
    start = Loom.Workers.start(state.i, state.ctx, command)
    started(state, command, start)

    # While it works, someone asks the run about it (not while settling).
    if match?({:ok, _}, start) and n > 0 and :rand.uniform(2) == 1,
      do: query_round(state, command.workflow_id, [command], n)

    {outcome, output, extra} =
      case :rand.uniform(10) do
        9 -> {:failed, %{"reason" => "worker"}, %{retryable: true}}
        10 -> {:failed, %{"reason" => "worker"}, %{retryable: false}}
        _ -> {:completed, %{"attempt" => command.attempt_id, "n" => n}, %{}}
      end

    report(state, command, outcome, output, extra)
  end

  # Only one claim ever starts an attempt.
  defp started(state, command, {:ok, _}) do
    key = {:started, command.attempt_id}

    unless :ets.insert_new(state.ledger, {key, command.claim_id}) or
             :ets.lookup(state.ledger, key) == [{key, command.claim_id}],
           do: fail!(state, "#{command.attempt_id} started under two claims")
  end

  defp started(_, _, _), do: :ok

  defp report(state, command, outcome, output, extra) do
    completion =
      Map.merge(command, %{outcome: outcome, output: output, receipt_ref: "w"})
      |> Map.merge(extra)

    case Loom.Workers.complete(state.i, state.ctx, completion) do
      {:ok, reply} = result ->
        # What the worker did, for inspection and the final check.
        :ets.insert(state.ledger, {{:remote, command.attempt_id}, outcome, output})
        again = Loom.Workers.complete(state.i, state.ctx, completion)

        unless again == {:ok, reply},
          do: fail!(state, "repeating completion of #{command.attempt_id} gave #{inspect(again)}")

        changed = %{completion | output: %{"other" => true}}

        if match?({:ok, _}, Loom.Workers.complete(state.i, state.ctx, changed)),
          do: fail!(state, "a changed completion of #{command.attempt_id} was accepted")

        result

      other ->
        other
    end
  end

  # Settling: a worker serves every attempt waiting for one.
  defp serve(state, run) do
    for build <- Enum.shuffle([:null, "b1", "b2"]), do: serve(state, run, build)
  end

  defp serve(state, run, build) do
    case Reads.pending(state.i, state.ctx, built(%{workflow_id: run}, build)) do
      {:ok, %{attempts: attempts}} ->
        for a <- attempts do
          command = %{
            workflow_id: run,
            attempt_id: a.attempt_id,
            claim_id: "settle-#{a.attempt_id}"
          }

          with {:ok, _} <- Loom.Workers.claim(state.i, state.ctx, built(command, build)),
               {:ok, _} = start <- Loom.Workers.start(state.i, state.ctx, command) do
            :ets.insert(state.ledger, {{:claimed, a.attempt_id}, run, build})
            started(state, command, start)
            report(state, command, :completed, %{"attempt" => a.attempt_id, "n" => 0}, %{})
          end
        end

      _ ->
        :ok
    end
  end

  ## Invariants

  # Every command answers {:ok, _} or {:error, %{code: atom}}; never a crash or
  # another shape.
  defp check_shape(_state, _action, :skip), do: :ok
  defp check_shape(_state, _action, {:ok, _}), do: :ok
  defp check_shape(_state, _action, {:error, %{code: code}}) when is_atom(code), do: :ok

  defp check_shape(state, action, result),
    do: fail!(state, "#{action} returned an unexpected shape: #{inspect(result)}")

  defp check(state) do
    state = discover(state)
    snaps = snapshots(state)
    check_flow(state, snaps)

    seen =
      Enum.reduce(snaps, state.seen, fn snap, seen ->
        run = snap.workflow_id
        before = Map.get(seen, run)

        if before do
          if snap.revision < before.revision,
            do: fail!(state, "#{run} revision went back: #{before.revision} -> #{snap.revision}")

          if before.status in @terminal and snap.status != before.status,
            do: fail!(state, "#{run} left terminal #{before.status} for #{snap.status}")
        end

        check_events(state, run, snap.revision)
        Map.put(seen, run, %{revision: snap.revision, status: snap.status})
      end)

    check_deadlines(state, snaps)
    check_crashes(state)
    check_schedules(state)
    check_breaker(state)
    check_attempts(state)
    %{state | seen: seen}
  end

  # A run ends at its deadline. A worker may hold a stopping run for its lease
  # (3 s); a suspended run waits for an operator, a held one has not started.
  defp check_deadlines(state, snaps) do
    now = System.system_time(:millisecond)

    for snap <- snaps,
        snap.status not in [:suspended, :held | @terminal],
        is_integer(snap.deadline_unix_ms) and now > snap.deadline_unix_ms + 15_000,
        {:ok, again} = Reads.get(state.i, state.ctx, snap.workflow_id),
        again.status not in [:suspended, :held | @terminal] do
      fail!(
        state,
        "#{snap.workflow_id} is #{again.status} #{now - snap.deadline_unix_ms} ms after its deadline: " <>
          "#{inspect(Enum.map(again.steps, &{&1.id, &1.status}))}\n  events: #{run_events(state, again)}"
      )
    end
  end

  # Under a max_running flow that queues or refuses, an account never has more
  # runs of the shared definition active (running, paused, suspended or
  # cancelling) than the limit. cancel_in_progress may overlap the newest run
  # with the old ones it is cancelling.
  defp check_flow(state, snaps) do
    with [_ | _] = flow <- Process.get(:fuzz_flow),
         max when is_integer(max) <- flow[:max_running],
         false <- flow[:strategy] == :cancel_in_progress do
      snaps
      |> Enum.filter(&(&1.name == "fuzz-shared" and &1.status not in [:held | @terminal]))
      |> Enum.group_by(&account(state, &1.workflow_id))
      |> Enum.each(fn {account, seen} ->
        # Read one after another, the first can have ended before the last began. Those
        # still active on a second read were so together.
        active =
          if length(seen) > max do
            for %{workflow_id: id} <- seen,
                {:ok, again} = Reads.get(state.i, state.ctx, id),
                again.status not in [:held | @terminal],
                do: again
          else
            []
          end

        if length(active) > max,
          do:
            fail!(
              state,
              "flow allows #{max} per account, #{inspect(account)} has " <>
                inspect(Enum.map(active, &{&1.workflow_id, &1.status}))
            )
      end)
    end
  end

  # The account a run was submitted for (copied to its rewinds and forks);
  # nil for runs the tester did not submit with one.
  defp account(state, run) do
    case :ets.lookup(state.ledger, {:account, run}) do
      [{_, account}] -> account
      [] -> nil
    end
  end

  # Event sequences are run revisions: strictly increasing, never past the run.
  defp check_events(state, run, revision) do
    case Reads.events(state.i, state.ctx, run, limit: 100) do
      {:ok, %{events: events}} ->
        sequences = Enum.map(events, & &1.sequence)

        unless sequences == Enum.uniq(Enum.sort(sequences)),
          do: fail!(state, "#{run} event sequences are not increasing: #{inspect(sequences)}")

        # Read the run after its events: the run may move on in between.
        {:ok, %{revision: now}} = Reads.get(state.i, state.ctx, run)

        if sequences != [] and List.last(sequences) > max(now, revision),
          do: fail!(state, "#{run} has event #{List.last(sequences)} past revision #{now}")

      other ->
        fail!(state, "events #{run} returned #{inspect(other)}")
    end
  end

  defp check_attempts(state) do
    twice =
      :ets.select(state.ledger, [
        {{{:attempt, :"$1"}, :"$2"}, [{:>, :"$2", 1}], [{{:"$1", :"$2"}}]}
      ])

    if twice != [], do: fail!(state, "attempts executed more than once: #{inspect(twice)}")
  end

  defp check_crashes(state) do
    case :ets.tab2list(state.crashes) |> Enum.reject(&expected_crash?/1) do
      [] -> :ok
      [{_, event} | _] -> fail!(state, "engine error report: #{format_event(event)}")
    end

    case :ets.match_object(state.ledger, {{:violation, :_}, :_, :_}) do
      [] -> :ok
      [{{_, attempt}, run, what} | _] -> fail!(state, "#{run} attempt #{attempt}: #{what}")
    end
  end

  # An injected crash kills an embedded attempt's process on purpose.
  defp expected_crash?({_, event}), do: format_event(event) =~ "fault_injected"

  defp format_event(%{msg: {:report, report}}),
    do: inspect(report, limit: 60, printable_limit: 2000)

  defp format_event(%{msg: {:string, s}}), do: IO.chardata_to_string(s)

  defp format_event(%{msg: {format, args}}),
    do: :io_lib.format(format, args) |> IO.chardata_to_string()

  defp format_event(event), do: inspect(event, limit: 60)

  ## Settling: give every run what it waits for until all have finished.

  # The run's own records, for a stuck run: step statuses as the run holds
  # them, child links and every attempt.
  defp stored(state, run) do
    store = :loom_services.store(:loom_instance.options(state.i))
    {:ok, p} = :loom_store.get(store, :projects, run)
    w = :loom_workflow.metadata(p)

    attempts =
      for e <- :loom_store.workflow_records(store, :executions, run) do
        # {:execution, id, project_id, task_id, attempt, status, ..., result}
        result = elem(e, 12)

        {elem(e, 1), elem(e, 3), elem(e, 5), Map.get(result, :reconciliation),
         Map.get(result, :remote_worker), :loom_continuation.certificate(e),
         Map.get(result, :operation_result)}
      end

    inspect(
      %{
        statuses: w.statuses,
        stop_target: Map.get(w, :stop_target),
        children: Map.get(w, :children),
        attempts: attempts
      },
      limit: :infinity,
      printable_limit: 4000
    )
  rescue
    error -> "unavailable: #{Exception.message(error)}"
  end

  # Workers come back first and report on every claim they still hold.
  defp settle(state) do
    state =
      if state.overrides != [] do
        asked = System.system_time(:millisecond)

        {:ok, _} =
          Loom.set_circuit_breaker(state.i, state.ctx, %{
            command_id: "settle-breaker",
            circuit_breaker: "fuzz-dep",
            state: :auto,
            reason: "settle"
          })

        %{
          state
          | overrides: state.overrides ++ [{:auto, asked, System.system_time(:millisecond)}]
        }
      else
        state
      end

    # Every limit is lifted, so denied and waiting work can go on.
    {:ok, budget} = Loom.budget(state.i, state.ctx)

    if budget.budget_microunits != :null,
      do:
        {:ok, _} =
          Loom.set_budget(
            state.i,
            state.ctx,
            Loom.Budget.change(budget, "settle-budget", nil, "settle")
          )

    {:ok, workers} = Loom.capacity(state.i, state.ctx)

    {:ok, _} =
      Loom.set_capacity(state.i, state.ctx, %{
        schema_version: 1,
        command_id: "settle-capacity",
        expected_revision: workers.revision,
        max_workers: 8,
        reason: "settle"
      })

    {:ok, open} = Loom.outstanding_capacity(state.i, state.ctx)

    {:ok, _} =
      Loom.set_outstanding_capacity(state.i, state.ctx, %{
        schema_version: 1,
        command_id: "settle-outstanding",
        expected_revision: open.revision,
        max_outstanding: :null,
        reason: "settle"
      })

    for {id, %{enabled: true}} <- state.schedules do
      {:ok, snap} = Reads.schedule(state.i, state.ctx, id)

      if snap.enabled,
        do:
          Loom.set_schedule(
            state.i,
            state.ctx,
            Loom.Schedule.change(snap, "settle-#{id}", false, "settle")
          )
    end

    # Every definition resumes, so held runs are released.
    for name <- ["fuzz-child", "fuzz-shared"] do
      {:ok, current} = Reads.definition_pause(state.i, state.ctx, name)

      if current.paused do
        {:ok, _} =
          Loom.set_definition_pause(state.i, state.ctx, %{
            command_id: "settle-definition-#{name}",
            name: name,
            expected_revision: current.revision,
            paused: false,
            reason: "settle"
          })
      end
    end

    for {_, claim} <- state.claims, do: finish(state, claim, 0)
    if state.events != %{}, do: Process.sleep(1_500)
    settle(%{state | claims: %{}}, 1)
  end

  defp settle(state, round) when round > 300 do
    stuck =
      snapshots(state)
      |> Enum.reject(&(&1.status in @terminal))
      |> Enum.map(&{&1.workflow_id, &1.status, Enum.map(&1.steps, fn s -> {s.id, s.status} end)})

    details =
      for {run, _, _} <- stuck do
        {:ok, snap} = Reads.get(state.i, state.ctx, run)
        {:ok, %{events: events}} = Reads.events(state.i, state.ctx, run, limit: 100)

        cancel =
          Loom.cancel(
            state.i,
            state.ctx,
            Loom.Workflow.cancellation(snap, "probe-cancel", "probe")
          )

        resume = Loom.resume(state.i, state.ctx, Loom.Workflow.resumption(snap, "probe-resume"))
        {:ok, setting} = Reads.worker_build(state.i, state.ctx)

        offered =
          for build <- [:null, "b1", "b2"],
              do: {build, Reads.pending(state.i, state.ctx, built(%{workflow_id: run}, build))}

        "#{run}\n  cancel: #{inspect(cancel)} resume: #{inspect(resume)}\n" <>
          "  pinned: #{inspect(snap.worker_build)} setting: #{inspect(Map.take(setting, [:current, :ramp, :rolled_back]))}\n" <>
          "  offered: #{inspect(offered, limit: 30)}\n" <>
          "  attempts: #{inspect(for s <- snap.steps, a <- s.attempts, do: {s.id, a.attempt_id, a.status, a.reconciliation.status, a.reconciliation.outcome, a.retry.status})}\n" <>
          "  continuation: #{inspect(Map.get(snap, :continuation), limit: 40)}\n" <>
          "  admission_hold: #{inspect(Map.get(snap, :admission_hold))}\n" <>
          "  stored: #{stored(state, run)}\n" <>
          "  steps: #{inspect(Enum.map(snap.steps, &Map.take(&1, [:id, :status, :attempts])), limit: 60, printable_limit: 500)}\n" <>
          "  kinds: #{inspect(for d <- [state.defs[run]], d != nil, st <- d.steps, do: {st.id, st[:kind], st[:operation] || st[:destination], st[:circuit_breaker]})}\n" <>
          "  breakers: #{inspect(Reads.circuit_breakers(state.i, state.ctx), limit: :infinity)}\n" <>
          "  reconcile: #{inspect(for st <- snap.steps, a <- st.attempts, a.status == :uncertain, do: {st.id, Loom.reconcile(state.i, state.ctx, Loom.Workflow.reconciliation(snap, st.id, a.attempt_id, "probe-" <> a.attempt_id))})}\n" <>
          "  yields: #{inspect(for st <- snap.steps, Map.has_key?(st, :yield), do: {st.id, st.yield})}\n" <>
          "  plans: #{inspect(for d <- [state.defs[run]], d != nil, st <- d.steps, st[:operation] == "agent", do: {st.id, st.input["plan"]})}\n" <>
          "  events: #{Enum.map_join(events, ", ", &"#{&1.sequence}:#{&1.type}")}"
      end

    fail!(
      state,
      "runs never finished: #{inspect(stuck, limit: :infinity)}\n" <> Enum.join(details, "\n")
    )
  end

  defp settle(state, round) do
    :ok = Loom.Testing.clear_faults(state.i)
    snaps = snapshots(state)
    live = Enum.reject(snaps, &(&1.status in @terminal))
    svc = %{state | ctx: state.svc_ctx}
    callees = Enum.reject(callees(state, snaps), &(&1.status in @terminal))
    Enum.each(callees, &nudge(svc, &1, round))
    Enum.each(live, &nudge(state, &1, round))
    live = live ++ callees

    # A compensation run starts after its run ended, when its notification is
    # delivered: wait for it to be there too.
    pending =
      for s <- snaps,
          %{workflow_id: undo} <- [compensation_of(s)],
          not Map.has_key?(state.runs, undo),
          do: undo

    pending = pending ++ unhandled(state, snaps)

    if live == [] and pending == [] do
      state
    else
      if live == [], do: Process.sleep(100)
      Process.sleep(50)
      settle(check(state), round + 1)
    end
  end

  # Failed runs whose on_failure handler has not started yet.
  defp unhandled(state, snaps) do
    handled = MapSet.new(snaps, &Map.get(&1, :handles_failure_of, :null))

    for snap <- snaps,
        snap.status == :failed,
        Map.has_key?(state.defs[snap.workflow_id] || %{}, :on_failure),
        not MapSet.member?(handled, snap.workflow_id),
        do: snap.workflow_id
  end

  # The service runs these runs called, read in the service's scope.
  # An ended run can keep an uncertain attempt, which holds its outstanding slot
  # until it is settled: the operator inspects it, or states its outcome when
  # nothing can tell. The run and its steps stay as they ended.
  defp settle_leftovers(state) do
    snaps = snapshots(state)

    for {ctx, snaps} <- [{state.ctx, snaps}, {state.svc_ctx, callees(state, snaps)}],
        snap <- snaps,
        snap.status in @terminal,
        step <- snap.steps,
        a <- step.attempts,
        a.status == :uncertain,
        get_in(a, [:capacity, :status]) == :held do
      settle_leftover(state, ctx, snap.workflow_id, step.id, a.attempt_id, 0)
    end
  end

  defp settle_leftover(state, ctx, run, step_id, attempt_id, tries) do
    {:ok, snap} = Reads.get(state.i, ctx, run)
    step = Enum.find(snap.steps, &(&1.id == step_id))
    a = Enum.find(step.attempts, &(&1.attempt_id == attempt_id))
    check = a.reconciliation
    id = "leftover-#{attempt_id}-#{tries}"

    if tries == 0, do: :ets.insert(state.ledger, {{:leftover, attempt_id}})

    cond do
      a.status != :uncertain or a.capacity.status != :held ->
        :ok

      tries > 200 ->
        fail!(state, "#{run}/#{step_id}/#{attempt_id} could not be settled: #{inspect(a)}")

      check.status == :checking ->
        Process.sleep(25)
        settle_leftover(state, ctx, run, step_id, attempt_id, tries + 1)

      check.supported and check.status == :not_checked ->
        command = Loom.Workflow.reconciliation(snap, step_id, attempt_id, id)

        case Loom.reconcile(state.i, ctx, command) do
          {:ok, _} -> :ok
          other -> fail!(state, "inspecting #{run}/#{step_id}/#{attempt_id}: #{inspect(other)}")
        end

        settle_leftover(state, ctx, run, step_id, attempt_id, tries + 1)

      # Nothing can tell (or inspection could not): the operator answers for it.
      true ->
        command = %{
          command_id: id,
          workflow_id: run,
          step_id: step_id,
          outcome: :failed,
          reason: "settle"
        }

        case Loom.resolve_step(state.i, ctx, command) do
          {:ok, _} -> :ok
          other -> fail!(state, "resolving #{run}/#{step_id}/#{attempt_id}: #{inspect(other)}")
        end

        settle_leftover(state, ctx, run, step_id, attempt_id, tries + 1)
    end
  end

  defp callees(state, snaps) do
    for snap <- snaps,
        step <- snap.steps,
        callee = Map.get(step, :service_workflow_id),
        is_binary(callee) do
      {:ok, callee} = Reads.get(state.i, state.svc_ctx, callee)
      callee
    end
  end

  defp compensation_of(snap) do
    case Map.get(snap, :compensation, :null) do
      %{workflow_id: _} = c -> c
      id when is_binary(id) -> %{workflow_id: id}
      _ -> nil
    end
  end

  defp nudge(state, snap, round) do
    id = "settle-#{round}-#{snap.workflow_id}"

    cond do
      snap.status == :paused ->
        Loom.unpause(state.i, state.ctx, %{
          schema_version: 1,
          command_id: id,
          workflow_id: snap.workflow_id,
          reason: "settle"
        })

      snap.status == :suspended ->
        recover(state, snap, id)

      true ->
        serve(state, snap.workflow_id)

        for step <- snap.steps do
          case step.status do
            :waiting_gate ->
              {:ok, command} = Loom.Workflow.decision(snap, step.id, id <> step.id, :approve, "r")
              Loom.decide_gate(state.i, state.ctx, command)

            :sleeping ->
              :ets.insert(state.ledger, {{:moved, snap.workflow_id}})

              Loom.reschedule_timer(state.i, state.ctx, %{
                schema_version: 1,
                command_id: id <> step.id <> "-wake",
                workflow_id: snap.workflow_id,
                step_id: step.id,
                delay_ms: 0,
                reason: "settle"
              })

            :waiting_signal ->
              # A journaled wait for an event shows as a wait for "event:<type>".
              waits_for = Map.get(yield_of(step), :signal_name)

              yield = %{
                event: is_binary(waits_for) and waits_for =~ ~r/^event:/,
                signal_name: waits_for
              }

              case Enum.find(snap.questions, &(&1.step_id == step.id)) do
                nil when yield.event ->
                  for account <- ["a1", "a2"],
                      do: agent_event(state, "#{id}-#{step.id}-#{account}", account)

                nil when yield.signal_name == "wp" ->
                  tokens =
                    :ets.match_object(state.ledger, {{:token, snap.workflow_id, step.id, :_}})

                  for {{_, _, _, token}} <- tokens,
                      do: complete_waitpoint(state, token, "#{id}-#{step.id}")

                nil when yield.signal_name == "req" ->
                  request(state, snap, step, id <> step.id, %{"q" => "settle"}, 300)

                nil ->
                  Loom.signal(state.i, state.ctx, %{
                    schema_version: 1,
                    command_id: id <> step.id,
                    workflow_id: snap.workflow_id,
                    expected_revision: snap.revision,
                    step_id: step.id,
                    signal_name: "go",
                    value: "settle"
                  })

                q ->
                  Loom.answer(state.i, state.ctx, %{
                    command_id: id <> step.id <> "-answer",
                    workflow_id: snap.workflow_id,
                    step_id: step.id,
                    key: q.key,
                    answer: %{"ok" => "settle"}
                  })
              end

            _ ->
              :ok
          end
        end
    end
  end

  # An operator's recovery of a suspended run: inspect each uncertain attempt,
  # then resume (verified complete) or retry (verified safe to repeat).
  defp recover(state, snap, id) do
    uncertain =
      for step <- snap.steps,
          step.status == :uncertain,
          attempt <- Enum.take(step.attempts, -1),
          attempt.status == :uncertain,
          do: {step, attempt}

    case uncertain do
      # Nothing unknown is left: continue the run, or end it when it cannot go on.
      [] ->
        resume_or_cancel(state, snap, id)

      _ ->
        for {step, attempt} <- uncertain do
          case get_in(attempt, [:reconciliation, :status]) do
            :not_checked ->
              Loom.reconcile(
                state.i,
                state.ctx,
                Loom.Workflow.reconciliation(snap, step.id, attempt.attempt_id, id <> "-inspect")
              )

            :checked ->
              check = attempt.reconciliation

              cond do
                snap.continuation.retry.eligible ->
                  Loom.retry(
                    state.i,
                    state.ctx,
                    Loom.Workflow.retry(snap, step.id, attempt.attempt_id, id <> "-retry")
                  )

                # A check that could not tell (an effect's cancellation, say):
                # an operator asks again, as the host may know by now.
                check.outcome == :uncertain and check.checks < check.limit ->
                  Loom.reconcile(
                    state.i,
                    state.ctx,
                    Loom.Workflow.reconciliation(
                      snap,
                      step.id,
                      attempt.attempt_id,
                      "#{id}-inspect-#{check.checks}"
                    )
                  )

                true ->
                  resume_or_cancel(state, snap, id)
              end

            _ ->
              :ok
          end
        end
    end
  end

  # Continue a suspended run, or end it when it cannot go on (a rejected gate
  # or a failure blocks resuming): what an operator does once nothing is unknown.
  # Any other refusal, now that every limit is lifted, is a run Loom holds for no
  # reason an operator could act on.
  @final_refusals [
    :incomplete_operation,
    :deadline_exceeded,
    :step_limit_reached,
    :attempt_limit_reached,
    :resume_limit_reached
  ]

  defp resume_or_cancel(state, snap, id) do
    case Loom.resume(state.i, state.ctx, Loom.Workflow.resumption(snap, id)) do
      {:error, %{code: code}} when code in @final_refusals ->
        cancel = Loom.Workflow.cancellation(snap, id <> "-c", "settle")
        result = Loom.cancel(state.i, state.ctx, cancel)

        if match?({:ok, _}, result),
          do: :ets.insert(state.ledger, {{:settle_cancel, snap.workflow_id}, code})

        result

      # It moved since it was read: the next round reads it again.
      {:error, %{code: code}} when code in [:stale_revision, :workflow_not_suspended] ->
        :ok

      {:error, refused} ->
        fail!(
          state,
          "#{snap.workflow_id} (#{snap.name}) cannot be resumed: #{inspect(refused)}\n" <>
            "  #{inspect(Map.get(snap, :continuation))}\n  #{inspect(Map.get(snap, :admission_hold))}\n" <>
            "  #{inspect(Enum.map(snap.steps, &{&1.id, &1.status}))}\n  #{run_events(state, snap)}"
        )

      ok ->
        ok
    end
  end

  ## Final checks on finished runs

  defp final(state) do
    settle_leftovers(state)
    snaps = Map.new(snapshots(state), &{&1.workflow_id, &1})
    check_lookups(state, snaps)
    check_undos(state, snaps)
    check_compensations(state, snaps)
    check_rewound_compensated(state, snaps)
    check_continued(state, snaps)
    check_handlers(state, snaps)
    check_stopped(state, snaps)
    check_start_at(state, snaps)
    check_branches(state, snaps)
    check_agents(state, snaps)
    check_queries_kept(state)
    check_remote(state, snaps)
    check_overrides(state, snaps)
    check_rate(state, snaps)
    check_events_delivered(state)
    check_loops(state, snaps)
    check_services(state, snaps)
    check_http(state, snaps)
    check_metadata(state, snaps)
    check_admissions(state, snaps)
    check_schedule_runs(state)
    check_replays(state, snaps)
    check_streams(state, snaps)
    check_reads(state)
    # Last: replaying runs the code again (its journal calls are answered).
    check_step_replays(state, snaps)

    for snap <- Map.values(snaps),
        snap.status == :completed,
        step <- snap.steps,
        output <- [Map.get(step, :output)],
        is_map(output),
        charges <- [output["charges"]],
        is_list(charges),
        charge <- charges do
      held = :ets.lookup(state.ledger, {:provider, charge["key"]})

      unless held == [{{:provider, charge["key"]}, charge["id"]}],
        do:
          fail!(
            state,
            "#{snap.workflow_id}/#{step.id} recorded #{inspect(charge)}, provider holds #{inspect(held)}"
          )
    end

    :ok
  end

  # A completed lookup, computed or reused from the cache, matches its own input.
  # A remote step's output is what a worker reported for one of its attempts,
  # unchanged (a rewound or forked run may reuse another run's attempt).
  defp check_remote(state, snaps) do
    for snap <- Map.values(snaps),
        step <- snap.steps,
        step.status == :completed,
        output <- [Map.get(step, :output)],
        is_map(output),
        Map.has_key?(output, "attempt") do
      reported = :ets.lookup(state.ledger, {:remote, output["attempt"]})

      unless reported == [{{:remote, output["attempt"]}, :completed, output}],
        do:
          fail!(
            state,
            "#{snap.workflow_id}/#{step.id} output #{inspect(output)}, worker reported #{inspect(reported)}"
          )
    end
  end

  defp check_lookups(state, snaps) do
    for {run, d} <- state.defs,
        def_step <- d.steps,
        def_step[:operation] == "lookup",
        step <- snaps[run].steps,
        step.id == def_step.id,
        step.status == :completed do
      key = def_step.input["key"]

      unless match?(%{"key" => ^key}, step.output),
        do: fail!(state, "#{run}/#{step.id} with key #{key} has output #{inspect(step.output)}")
    end
  end

  # Every undo targets a run that ended without completing, and a step or
  # journaled call that declared an undo.
  defp check_undos(state, snaps) do
    for {{:undo, _}, undo} <- :ets.match_object(state.ledger, {{:undo, :_}, :_}) do
      target = snaps[undo["workflow_id"]]

      unless target && target.status in [:failed, :cancelled, :rejected],
        do: fail!(state, "undo of a run that did not fail: #{inspect(undo)}")

      declared =
        case state.defs[undo["workflow_id"]] do
          nil ->
            true

          d ->
            step = Enum.find(d.steps, &(&1.id == undo["step_id"]))

            step != nil and
              if undo["call"] == :null,
                do: Map.has_key?(step, :compensate),
                else: step[:operation] == "charge" and step.input["undo"] == true
        end

      unless declared, do: fail!(state, "undo of a step without one: #{inspect(undo)}")
    end
  end

  # A run that ended without completing after an undoable step completed is
  # compensated, and its compensation finishes unless an operator cancelled it.
  defp check_compensations(state, snaps) do
    for {run, d} <- state.defs,
        snap = snaps[run],
        snap.status in [:failed, :cancelled, :rejected],
        Enum.any?(d.steps, fn s ->
          Map.has_key?(s, :compensate) and
            Enum.any?(snap.steps, &(&1.id == s.id and &1.status == :completed))
        end) do
      case snap.compensation do
        %{workflow_id: undo} ->
          compensation_finished(state, snaps, run, undo)

        undo when is_binary(undo) ->
          compensation_finished(state, snaps, run, undo)

        other ->
          fail!(state, "#{run} ended #{snap.status} with no compensation: #{inspect(other)}")
      end
    end
  end

  # A rewind of a compensated run never reuses a step whose work the
  # compensation undid.
  defp check_rewound_compensated(state, snaps) do
    for snap <- Map.values(snaps),
        # A fork of a live run (forked_at_unix_ms) copies what the run had then,
        # before anything was undone.
        %{workflow_id: from} = rewound <- [Map.get(snap, :rewound_from)],
        not Map.has_key?(rewound, :forked_at_unix_ms),
        original = snaps[from],
        original != nil and Map.get(original, :compensation, :null) != :null,
        d = state.defs[from],
        d != nil,
        step <- snap.steps,
        Map.get(step, :reused) == true,
        declared = Enum.find(d.steps, &(&1.id == step.id)),
        Map.has_key?(declared, :compensate) or
          (declared[:operation] == "charge" and declared.input["undo"] == true),
        Enum.any?(original.steps, &(&1.id == step.id and &1.status == :completed)) do
      {:ok, %{events: events}} = Reads.events(state.i, state.ctx, from, limit: 100)

      fail!(
        state,
        "#{snap.workflow_id} reused #{step.id}, which the compensation of #{from} undid\n" <>
          "  rewound_from: #{inspect(snap.rewound_from)} created #{inspect(Map.get(snap, :created_at_unix_ms))}\n" <>
          "  original: #{original.status} compensation #{inspect(original.compensation)} " <>
          "#{inspect(Enum.map(original.steps, &{&1.id, &1.status}))}\n" <>
          "  events: #{Enum.map_join(events, ", ", &"#{&1.sequence}:#{&1.type}@#{Map.get(&1, :at_unix_ms, Map.get(&1, :at))}")}\n" <>
          "  new run steps: #{inspect(Enum.map(snap.steps, &{&1.id, &1.status, Map.get(&1, :reused)}))}"
      )
    end
  end

  # A continued run's successors are exactly the runs its own (not reused)
  # steps name, one per step that continued; a successor no step names was
  # started by a step the run stopped before it finished, and is cancelled.
  # A delayed run queues no attempt of its own before its start time. A reused
  # step (rewind) keeps the attempts of the run it was copied from.
  defp check_start_at(state, snaps) do
    for snap <- Map.values(snaps),
        at = Map.get(snap, :start_at_unix_ms, :null),
        is_integer(at),
        step <- snap.steps,
        Map.get(step, :reused) != true,
        a <- step.attempts,
        is_integer(a.queued_at_unix_ms) and a.queued_at_unix_ms < at do
      fail!(
        state,
        "#{snap.workflow_id} queued #{a.attempt_id} at #{a.queued_at_unix_ms}, before its start at #{at}"
      )
    end
  end

  defp check_breaker(state) do
    {:ok, %{circuit_breakers: breakers}} = Reads.circuit_breakers(state.i, state.ctx)
    [b] = Enum.filter(breakers, &(&1.name == "fuzz-dep"))

    unless b.state in [:closed, :open, :half_open] and b.probes_in_flight <= b.config.probes,
      do: fail!(state, "breaker reads #{inspect(b)}")

    case List.last(state.overrides) do
      {forced, _, _} when forced in [:open, :closed] ->
        unless b.state == forced and b.override == forced,
          do: fail!(state, "breaker forced #{forced} reads #{inspect(b)}")

      _ ->
        :ok
    end
  end

  # Steps of the runs the tester submitted, with their definitions.
  defp guarded_attempts(state, snaps, guarded?) do
    for {run, d} <- state.defs,
        snap = snaps[run],
        snap != nil,
        s <- d.steps,
        guarded?.(s),
        step = Enum.find(snap.steps, &(&1.id == s.id)),
        step != nil,
        Map.get(step, :reused) != true,
        a <- step.attempts,
        is_integer(a.queued_at_unix_ms),
        do: {run, step.id, a}
  end

  # While an operator held the breaker open, no step guarded by it queued an
  # attempt.
  defp check_overrides(state, snaps) do
    windows =
      state.overrides
      |> Enum.zip(Enum.drop(state.overrides, 1) ++ [{:end, :infinity, :infinity}])
      |> Enum.flat_map(fn
        {{:open, _, from}, {_, until, _}} -> [{from, until}]
        _ -> []
      end)

    for {run, step, a} <- guarded_attempts(state, snaps, &(&1[:circuit_breaker] == "fuzz-dep")),
        {from, until} <- windows,
        a.queued_at_unix_ms > from and a.queued_at_unix_ms < until do
      fail!(
        state,
        "#{run} #{step} queued #{a.attempt_id} at #{a.queued_at_unix_ms} while the breaker was forced open (#{from}..#{until})"
      )
    end
  end

  # A bucket holds at most `limit` units and refills `limit` a second, so no
  # second admits more than twice the largest limit it ever had.
  defp check_rate(state, snaps) do
    times =
      guarded_attempts(state, snaps, &(&1[:rate_limits] != nil))
      |> Enum.map(fn {_, _, a} -> a.queued_at_unix_ms end)
      |> Enum.sort()

    busiest =
      times
      |> Enum.map(fn t -> Enum.count(times, &(&1 >= t and &1 < t + 1_000)) end)
      |> Enum.max(fn -> 0 end)

    if busiest > 2 * state.max_rate,
      do: fail!(state, "#{busiest} rate-limited attempts in one second, limit #{state.max_rate}")
  end

  defp check_schedules(state) do
    for {id, %{kind: kind}} <- state.schedules do
      # The queue first: a slot that starts in between is then in the history.
      {:ok, snap} = Reads.schedule(state.i, state.ctx, id)
      queued = MapSet.new(snap.backfill, & &1.command_id)
      occurrences = occurrences(state, id)
      check_manual(state, id, occurrences)
      check_backfills(state, id, queued, occurrences)

      runs = for %{workflow_id: run} <- occurrences, is_binary(run), do: run
      # Manual triggers and backfills start runs of their own.
      timed = for %{workflow_id: run, kind: :scheduled} <- occurrences, is_binary(run), do: run

      if kind == :once and length(timed) > 1,
        do: fail!(state, "one-off schedule #{id} started #{inspect(timed)}")

      if kind == :forbid do
        unfinished =
          runs
          |> Enum.reverse()
          |> Enum.filter(fn run ->
            {:ok, snap} = Reads.get(state.i, state.ctx, run)
            snap.status not in @terminal
          end)

        if length(unfinished) > 1,
          do:
            fail!(state, "schedule #{id} forbids overlap but runs #{inspect(unfinished)} overlap")
      end
    end
  end

  defp occurrences(state, id, after_sequence \\ 0) do
    {:ok, page} = Reads.schedule_history(state.i, state.ctx, id, after_sequence: after_sequence)

    if page.has_more,
      do: page.occurrences ++ occurrences(state, id, page.next_cursor),
      else: page.occurrences
  end

  defp check_manual(state, id, occurrences) do
    for {^id, receipt} <- state.manual do
      unless Enum.any?(
               occurrences,
               &(&1.occurrence_id == receipt.occurrence_id and &1.kind == :manual)
             ),
             do: fail!(state, "manual trigger #{inspect(receipt)} of #{id} is not in its history")
    end
  end

  defp check_backfills(state, id, queued, occurrences) do
    for {^id, command_id, expected} <- state.backfills do
      ran =
        for o <- occurrences,
            o.kind == :backfill,
            Map.get(o, :backfill_command_id) == command_id,
            do: o.scheduled_for_unix_ms

      drained = not MapSet.member?(queued, command_id)

      unless ran == Enum.take(expected, length(ran)) and (not drained or ran == expected),
        do:
          fail!(
            state,
            "backfill #{command_id} of #{id} ran slots #{inspect(ran)} " <>
              "(#{if drained, do: "drained", else: "queued"}), expected #{inspect(expected)}"
          )
    end
  end

  # Every run a schedule started names its occurrence.
  defp check_schedule_runs(state) do
    for {id, _} <- state.schedules, o <- occurrences(state, id), is_binary(o.workflow_id) do
      {:ok, snap} = Reads.get(state.i, state.ctx, o.workflow_id)
      slot = snap.schedule

      expected = %{
        schedule_id: id,
        occurrence_id: o.occurrence_id,
        kind: o.kind,
        scheduled_for_unix_ms: o.scheduled_for_unix_ms
      }

      actual =
        if is_map(slot),
          do: Map.merge(%{scheduled_for_unix_ms: :null}, Map.take(slot, Map.keys(expected))),
          else: slot

      unless actual == expected,
        do:
          fail!(
            state,
            "#{o.workflow_id} reports schedule #{inspect(slot)}, its occurrence #{inspect(o)}"
          )
    end
  end

  defp check_continued(state, snaps) do
    successors =
      for snap <- Map.values(snaps),
          from = Map.get(snap, :continued_from, :null),
          from != :null,
          do: {from, snap.workflow_id}

    for {from, runs} <- Enum.group_by(successors, &elem(&1, 0), &elem(&1, 1)) do
      steps = snaps[from].steps

      # A reused step (rewind) keeps its recorded output, naming the successor
      # of the run it was copied from.
      named =
        for s <- steps,
            Map.get(s, :reused) != true,
            is_map(s.output),
            s.output["continued_as"],
            do: s.output["continued_as"]

      # A run that stopped (cancelled, failed, rejected) while a step was
      # continuing cancels that successor.
      unnamed =
        Enum.reject(runs -- named, fn r ->
          snaps[from].status in [:cancelled, :failed, :rejected] and
            snaps[r].status == :cancelled
        end)

      # A successor started after the run list was read is not in it yet: it
      # counts when it exists and continues this run.
      missing =
        Enum.reject(named -- runs, fn m ->
          match?({:ok, %{continued_from: ^from}}, Reads.get(state.i, state.ctx, m))
        end)

      if missing != [] or unnamed != [] or length(Enum.uniq(named)) != length(named) do
        {:ok, %{events: events}} = Reads.events(state.i, state.ctx, from, limit: 100)

        fail!(
          state,
          "#{from} continued as #{inspect(runs)}; its steps name #{inspect(named)}\n" <>
            "  #{from}: #{snaps[from].status} " <>
            inspect(Enum.map(steps, &Map.take(&1, [:id, :status, :output])),
              limit: :infinity,
              printable_limit: 4000
            ) <>
            "\n  events: #{Enum.map_join(events, ", ", &"#{&1.sequence}:#{&1.type}")}" <>
            "\n  rewound_from: #{inspect(Map.get(snaps[from], :rewound_from))}" <>
            "\n  reused: #{inspect(for s <- steps, Map.get(s, :reused) == true, do: s.id)}" <>
            "\n  missing: #{inspect(for m <- missing, do: {m, Reads.get(state.i, state.ctx, m) |> elem(0), snaps[m] && snaps[m].continued_from})}" <>
            "\n  successors: #{inspect(for r <- runs, do: {r, snaps[r].status})}"
        )
      end
    end
  end

  # A failed run that declares a handler has exactly one, told what failed; no
  # other run has any.
  defp check_handlers(state, snaps) do
    handlers =
      snaps
      |> Map.values()
      |> Enum.filter(&(Map.get(&1, :handles_failure_of, :null) != :null))
      |> Enum.group_by(& &1.handles_failure_of)

    for {run, d} <- state.defs, snap = snaps[run], Map.has_key?(d, :on_failure) do
      mine = Map.get(handlers, run, [])

      # A rewind of the handler (which the tester may ask for) is a run of its own.
      told =
        for h <- mine, t <- :ets.lookup(state.ledger, {:handled, run, h.workflow_id}), do: t

      failed = for s <- snap.steps, s.status == :failed, do: s.id

      # The tester may have cancelled the handler.
      ok =
        if snap.status == :failed and
             Enum.any?(mine, &MapSet.member?(state.cancelled, &1.workflow_id)),
           do: length(mine) == 1,
           else: handled_once?(snap, mine, told, failed)

      unless ok,
        do:
          fail!(
            state,
            "#{run} ended #{snap.status} (failed steps #{inspect(failed)}) with handlers " <>
              "#{inspect(Enum.map(mine, &{&1.workflow_id, &1.status}))}, told #{inspect(told)}" <>
              inspect(
                for h <- mine, do: :ets.lookup(state.ledger, {:settle_cancel, h.workflow_id})
              ) <>
              Enum.map_join(
                mine,
                &"\n  #{inspect(&1.steps, limit: 60)}\n  #{run_events(state, &1)}"
              )
          )
    end

    for {run, _} <- handlers, d = state.defs[run], not Map.has_key?(d, :on_failure) do
      fail!(state, "#{run} declares no handler but has #{inspect(handlers[run])}")
    end
  end

  defp handled_once?(%{status: :failed}, [%{status: :completed}], [{_, told}], failed),
    do: Enum.sort(failed) == Enum.sort(for s <- told["failed_steps"], do: s["step_id"])

  defp handled_once?(%{status: :failed}, _, _, _), do: false
  defp handled_once?(_, mine, told, _), do: mine == [] and told == []

  # A run still going when its stop event was published did not complete, unless
  # it was about to. A suspended one may be resumed and complete before its held
  # cancel is delivered again (once a second): only its time going counts.
  defp check_stopped(state, snaps) do
    for {{:stopped, run}, at, was} <- :ets.match_object(state.ledger, {{:stopped, :_}, :_, :_}),
        snap = snaps[run],
        snap.status == :completed,
        was != :suspended,
        snap.finished_at_unix_ms - at > 3_000 do
      fail!(
        state,
        "#{run} was #{was} when its stop event was published at #{at}, and completed at " <>
          "#{snap.finished_at_unix_ms}\n  events: #{run_events(state, snap)}"
      )
    end
  end

  # A run_if branch ran exactly when its condition held.
  defp check_branches(state, snaps) do
    for snap <- Map.values(snaps),
        snap.status == :completed,
        branch <- snap.steps,
        String.ends_with?(branch.id, "b"),
        wait = Enum.find(snap.steps, &(&1.id == String.trim_trailing(branch.id, "b"))),
        wait != nil do
      timed_out = is_map(wait.output) and wait.output["timed_out"] == true

      expected =
        cond do
          wait.status == :skipped -> :skipped
          timed_out -> :completed
          true -> :skipped
        end

      unless branch.status == expected,
        do:
          fail!(
            state,
            "#{snap.workflow_id}/#{branch.id} is #{branch.status} after wait " <>
              "#{wait.status} #{inspect(wait.output)}"
          )
    end
  end

  # What agent steps did through the journal matches what Loom holds.
  defp check_agents(state, snaps) do
    for snap <- Map.values(snaps), snap.status in @terminal, snap.questions != [] do
      fail!(
        state,
        "#{snap.workflow_id} ended #{snap.status} with open questions #{inspect(snap.questions)}"
      )
    end

    agents =
      for {run, d} <- state.defs,
          def_step <- d.steps,
          def_step[:operation] == "agent",
          step <- snaps[run].steps,
          step.id == def_step.id,
          step.status == :completed,
          # A step an operator resolved has the output they gave it.
          is_map(step.output) and is_list(step.output["plan"]),
          do: {snaps[run], def_step, step}

    ops =
      for {snap, def_step, step} <- agents,
          {op, planned} <- Enum.zip(step.output["plan"], def_step.input["plan"]),
          do: {snap, step, op, planned}

    check_counter(state, snaps, ops)

    for {snap, step, op, planned} <- ops do
      where = "#{snap.workflow_id}/#{step.id}"

      unless op["op"] == planned["op"],
        do: fail!(state, "#{where} ran #{inspect(op)} for planned #{inspect(planned)}")

      case op do
        %{"op" => "ask", "answer" => answer} when answer != "timeout" ->
          unless is_map(answer) and Map.has_key?(answer, "ok"),
            do: fail!(state, "#{where} got answer #{inspect(answer)} outside its schema")

        %{"op" => "note", "key" => key, "read" => read} ->
          "note/" <> rest = key
          [writer | _] = String.split(rest, "/")

          unless read == %{"by" => writer} or
                   (read in [nil, :null] and :ets.member(state.ledger, {:mem_deleted, key})),
                 do: fail!(state, "#{where} read back #{inspect(read)} from #{key}")

          # A note kept without a time to live is still there, unless the
          # tester deleted it.
          if planned["ttl_ms"] == nil and not :ets.member(state.ledger, {:mem_deleted, key}) do
            {:ok, held} = Loom.get_memory(state.i, state.ctx, "fuzz", key)

            unless held.value == %{"by" => writer},
              do: fail!(state, "#{where}: memory #{key} holds #{inspect(held)}")
          end

        # Written, deleted and gone, then and now.
        %{"op" => "forget", "key" => key} ->
          unless is_integer(op["written"]) and op["written"] > 0 and
                   op["deleted"] == %{"deleted" => true, "revision" => 0} and
                   op["read"]["revision"] == 0 and op["read"]["value"] in [nil, :null],
                 do: fail!(state, "#{where} forgot #{inspect(op)}")

          case Loom.get_memory(state.i, state.ctx, "fuzz", key) do
            {:ok, %{revision: 0}} -> :ok
            other -> fail!(state, "#{where}: deleted #{key} reads #{inspect(other)}")
          end

        # In key order, each once, only this run's notes with what it wrote
        # (a reused step shows the run it was copied from).
        %{"op" => "list", "listed" => listed, "prefix" => "note/" <> rest = prefix} ->
          keys = Enum.map(listed, & &1["key"])
          writer = String.trim_trailing(rest, "/")

          unless keys == Enum.sort(Enum.uniq(keys)) and
                   Enum.all?(keys, &String.starts_with?(&1, prefix)) and
                   Enum.all?(listed, &(&1["value"] == %{"by" => writer})) and
                   writer in lineage(state, snap.workflow_id),
                 do: fail!(state, "#{where} listed #{inspect(listed)} for #{prefix}")

        %{"op" => "par", "calls" => calls} ->
          for {_, charge} <- calls, do: check_provided(state, where, charge)

        %{"op" => "jmap", "results" => results} ->
          unless Enum.map(results, & &1["item"]) == Enum.to_list(1..planned["items"]),
            do: fail!(state, "#{where} mapped #{inspect(results)} for #{inspect(planned)}")

          for r <- results, do: check_provided(state, where, r)

        # Woken no earlier than planned, unless an operator moved a timer.
        %{"op" => "until", "woke" => woke} ->
          moved =
            Enum.any?(lineage(state, snap.workflow_id), &:ets.member(state.ledger, {:moved, &1}))

          if not moved and woke < planned["at"],
            do: fail!(state, "#{where} woke at #{woke}, before #{planned["at"]}")

        %{"op" => "event", "got" => id} when id != "timeout" ->
          published = :ets.lookup(state.ledger, {:agent_event, id})
          expected = [{{:agent_event, id}, %{"account" => planned["account"]}}]

          unless published == expected and op["payload"] == %{"account" => planned["account"]},
            do:
              fail!(
                state,
                "#{where} got event #{inspect(op)} for #{inspect(planned)}, published #{inspect(published)}"
              )

        # Woken through a token this step (or the step it was copied from) handed out.
        %{"op" => "waitpoint", "got" => got} when got != "timeout" ->
          token =
            case got do
              %{"wp" => sent} -> :ets.lookup(state.ledger, {:wp_sent, sent})
              _ -> []
            end

          held =
            for [{_, token}] <- [token],
                run <- lineage(state, snap.workflow_id),
                :ets.member(state.ledger, {:token, run, step.id, token}),
                do: run

          if held == [],
            do:
              fail!(
                state,
                "#{where} got #{inspect(got)} through token #{inspect(token)}, not its own"
              )

        %{"op" => "request", "got" => got} = op when got != "timeout" ->
          unless match?(%{"q" => _}, got) and op["responded"] == "ok",
            do: fail!(state, "#{where} handled request #{inspect(op)}")

        %{"op" => "any", "got" => "event", "value" => event} ->
          check_child_results(state, where, op)
          published = :ets.lookup(state.ledger, {:agent_event, event["id"]})
          expected = [{{:agent_event, event["id"]}, %{"account" => planned["account"]}}]

          unless published == expected and event["payload"] == %{"account" => planned["account"]},
            do: fail!(state, "#{where} got #{inspect(op)} for #{inspect(planned)}")

        %{"op" => "any", "got" => "child", "value" => value} ->
          check_child_results(state, where, op)

          unless Map.take(value, ["status", "workflow_id"]) == hd(op["children"]),
            do: fail!(state, "#{where} got child #{inspect(op)}")

        %{"refused" => code} ->
          fail!(state, "#{where} could not start its children: #{code}")

        %{"children" => _} ->
          check_child_results(state, where, op)

        %{"message_id" => id} when is_binary(id) ->
          check_message(state, snap, step, id, op["value"])

        _ ->
          :ok
      end
    end

    check_received_once(state, ops)
    check_scores(state, agents)
    check_listed_notes(state, agents)

    # A step never takes the same event at two waits.
    for {snap, _, step} <- agents do
      ids =
        for op <- step.output["plan"],
            id <- [event_taken(op)],
            is_binary(id) and id != "timeout",
            do: id

      unless ids == Enum.uniq(ids),
        do: fail!(state, "#{snap.workflow_id}/#{step.id} took an event twice: #{inspect(ids)}")
    end
  end

  # A listing has every note its step wrote before it without a time to live,
  # unless the tester deleted that note from outside.
  defp check_listed_notes(state, agents) do
    for {snap, def_step, step} <- agents do
      Enum.zip(step.output["plan"], def_step.input["plan"])
      |> Enum.reduce([], fn
        {%{"op" => "note", "key" => key}, planned}, written
        when not is_map_key(planned, "ttl_ms") ->
          [key | written]

        {%{"op" => "list", "listed" => listed}, _}, written ->
          keys = MapSet.new(listed, & &1["key"])

          for key <- written,
              not MapSet.member?(keys, key),
              not :ets.member(state.ledger, {:mem_deleted, key}),
              do:
                fail!(
                  state,
                  "#{snap.workflow_id}/#{step.id} wrote #{key}, a later list missed it: #{inspect(listed)}"
                )

          written

        _, written ->
          written
      end)
    end

    # At the end, a listing from outside has every such note of every run.
    kept =
      for {_, def_step, step} <- agents,
          {%{"op" => "note", "key" => key}, planned} <-
            Enum.zip(step.output["plan"], def_step.input["plan"]),
          not is_map_key(planned, "ttl_ms"),
          not :ets.member(state.ledger, {:mem_deleted, key}),
          into: MapSet.new(),
          do: key

    listed = MapSet.new(list_memory(state, "note/", Enum.random([1, 7, 100])), & &1["key"])
    missing = MapSet.difference(kept, listed)

    unless MapSet.size(missing) == 0,
      do: fail!(state, "the notes #{inspect(MapSet.to_list(missing))} are not listed")
  end

  defp event_taken(%{"op" => "event", "got" => id}), do: id
  defp event_taken(%{"op" => "any", "got" => "event", "value" => %{"id" => id}}), do: id
  defp event_taken(_), do: nil

  defp check_child_results(state, where, %{"children" => children}) do
    for c <- children do
      {:ok, child} = Reads.get(state.i, state.ctx, c["workflow_id"])

      unless Atom.to_string(child.status) == c["status"] and child.status in @terminal,
        do: fail!(state, "#{where} joined #{inspect(c)}, the child is #{child.status}")
    end
  end

  defp check_provided(state, where, %{"key" => key, "id" => id}) do
    held = :ets.lookup(state.ledger, {:provider, key})

    unless held == [{{:provider, key}, id}],
      do: fail!(state, "#{where} recorded #{key} => #{id}, provider holds #{inspect(held)}")
  end

  # A completed loop was satisfied at the iteration its verifier first says
  # so, and only within its iterations.
  defp check_loops(state, snaps) do
    for {run, d} <- state.defs,
        %{kind: :loop} = loop <- d.steps,
        snap = snaps[run],
        step <- snap.steps,
        step.id == loop.id,
        step.status == :completed do
      at = loop.verify.input["satisfy_at"]

      unless at <= loop.max_iterations and step.output["iteration"] == at,
        do:
          fail!(
            state,
            "#{run}/#{loop.id} completed with #{inspect(step.output)}, satisfied at #{at} of #{loop.max_iterations}"
          )
    end
  end

  # Every admitted attempt was admitted under a limit the tester set, within
  # it; nothing was admitted while new admissions were closed. Once every run
  # has ended, no attempt still holds a budget reservation or an outstanding
  # operation slot.
  defp tally(state, key) do
    case :ets.lookup(state.ledger, {:tally, key}) do
      [{_, n}] -> n
      [] -> 0
    end
  end

  # A replayed run reports its original and runs the same definition.
  defp check_replays(state, snaps) do
    for {{:replayed, new}, from} <- :ets.match_object(state.ledger, {{:replayed, :_}, :_}) do
      snap = snaps[new]

      unless snap.replayed_from == from and snap.name == snaps[from].name,
        do:
          fail!(
            state,
            "#{new} replays #{from} but reports #{inspect(snap.replayed_from)} (#{snap.name})"
          )
    end
  end

  # Each finished run's stream reads complete: every entry an attempt emitted,
  # once, in order, numbered from 1, and nothing else.
  defp check_streams(state, snaps) do
    for {ctx, runs} <- [
          {state.ctx, Map.values(snaps)},
          {state.svc_ctx, callees(state, Map.values(snaps))}
        ],
        snap <- runs do
      run = snap.workflow_id
      entries = read_stream(state, ctx, run, 0, [])
      seqs = Enum.map(entries, & &1.sequence)

      unless seqs == Enum.to_list(1..length(seqs)//1),
        do: fail!(state, "stream of #{run} has sequences #{inspect(seqs)}")

      check_entries(state, run, entries)
      :ets.update_counter(state.ledger, {:tally, :streamed}, length(entries), {nil, 0})

      for [seq, attempt] <- :ets.match(state.ledger, {{:emitted, run, :"$1"}, :"$2"}),
          not Enum.any?(entries, &(&1.sequence == seq and &1.attempt_id == attempt)),
          do:
            fail!(
              state,
              "#{attempt} emitted #{run} entry #{seq}; the stream holds #{inspect(entries, limit: 20)}"
            )
    end
  end

  defp read_stream(state, ctx, run, from, acc) do
    case Reads.stream(state.i, ctx, run, after: from, limit: Enum.random(1..7)) do
      {:ok, %{entries: [], complete: complete, workflow_status: status}} ->
        unless complete,
          do: fail!(state, "stream of #{run} (#{status}) is not complete after #{from}")

        Enum.reverse(acc)

      {:ok, %{entries: entries, next_after: next}} ->
        read_stream(state, ctx, run, next, Enum.reverse(entries, acc))

      other ->
        fail!(state, "stream of #{run} after #{from} returned #{inspect(other)}")
    end
  end

  defp check_entries(state, run, entries) do
    for e <- entries do
      unless e.channel == "work" and
               e.data == %{"attempt" => e.attempt_id, "step" => e.data["step"]} and
               :ets.member(state.ledger, {:emitting, e.attempt_id}),
             do: fail!(state, "stream of #{run} holds #{inspect(e)}, which no attempt emitted")

      case :ets.lookup(state.ledger, {:emitted, run, e.sequence}) do
        [] ->
          :ok

        [{_, attempt}] when attempt == e.attempt_id ->
          :ok

        [{_, attempt}] ->
          fail!(state, "#{attempt} emitted #{run} entry #{e.sequence}, read as #{inspect(e)}")
      end
    end
  end

  # A completed journaled step replays against its code with no divergence:
  # the check before deploying a change passes when nothing changed.
  defp check_step_replays(state, snaps) do
    modules = %{"agent" => Agent, "charge" => Charge, "session" => Session}

    candidates =
      for snap <- Map.values(snaps),
          d = state.defs[snap.workflow_id],
          d != nil,
          step <- snap.steps,
          step.status == :completed,
          # A step reused by a rewind or fork has no attempt of its own.
          Enum.any?(step.attempts, &(&1.status == :completed)),
          planned = Enum.find(d.steps, &(&1.id == step.id)),
          module = modules[planned[:operation]],
          module != nil,
          do: {snap, step, planned.operation, module}

    for {snap, step, operation, module} <- Enum.take_random(candidates, 40) do
      options = %{ledger: state.ledger, replay: true}

      case Loom.Testing.replay(state.i, state.ctx, snap.workflow_id, step.id, module, options) do
        {:ok, %{status: :ok, completed: true}} ->
          :ets.update_counter(state.ledger, {:tally, :step_replays}, 1, {nil, 0})

        other ->
          fail!(
            state,
            "replaying #{snap.workflow_id}/#{step.id} (#{operation}) against its code: " <>
              inspect(other, limit: 40) <>
              " journal #{inspect(journal_keys(state, snap.workflow_id, step.id), limit: :infinity)}" <>
              " from #{inspect(Map.take(snap, [:rewound_from, :forked_from, :replayed_from]))}" <>
              " run #{snap.status} output #{inspect(step.output, limit: :infinity)}" <>
              " attempts #{inspect(Enum.map(step.attempts, &{&1.attempt_id, &1.status}))}" <>
              " swallowed #{inspect(:ets.match_object(state.ledger, {{:swallowed, snap.workflow_id, :_, :_}, :_}))}" <>
              " events #{run_events(state, snap)}"
          )
      end
    end
  end

  defp journal_keys(state, run, step) do
    case Loom.journal(state.i, state.ctx, run, step) do
      {:ok, %{entries: entries}} ->
        Enum.map(entries, &Map.take(&1, [:key, :status, :attempt_id, :generation, :reused_count]))

      other ->
        other
    end
  end

  # A finished run's event types, oldest first, to tell how it ended.
  defp run_events(state, snap) do
    Enum.find_value([state.ctx, state.svc_ctx], "unreadable", fn ctx ->
      case Reads.events(state.i, ctx, snap.workflow_id, limit: 200) do
        {:ok, %{events: events}} -> Enum.map_join(events, ",", &"#{&1.sequence}:#{&1.type}")
        _ -> nil
      end
    end)
  end

  defp check_admissions(state, snaps) do
    all = Map.values(snaps) ++ callees(state, Map.values(snaps))

    for snap <- all, step <- snap.steps, a <- step.attempts do
      where = "#{snap.workflow_id}/#{step.id}/#{a.attempt_id}"
      budget = Map.get(a, :budget, %{})
      capacity = Map.get(a, :capacity, %{})

      if budget[:reason] == :admitted do
        limit = budget.limit_at_admission

        unless MapSet.member?(state.budgets, limit || :null) and
                 (limit in [nil, :null] or budget.reserved_microunits <= limit),
               do:
                 fail!(
                   state,
                   "#{where} admitted with budget #{inspect(budget)}, limits set #{inspect(state.budgets)}"
                 )
      end

      if budget[:status] == :reserved,
        do:
          fail!(
            state,
            "#{where} of a finished run (#{snap.status}, #{snap.name}) still holds its budget reservation " <>
              "#{inspect(budget)}: attempt #{a.status} events #{run_events(state, snap)} step #{inspect(Map.take(step, [:status, :kind, :operation]))} " <>
              "attempt #{inspect(Map.drop(a, [:budget, :capacity]), limit: 40)}"
          )

      if capacity[:status] == :denied and capacity[:reason] != :budget_denied and
           Process.get(:fuzz_when_full) == :wait,
         do: fail!(state, "#{where} was refused, not kept waiting: #{inspect(capacity)}")

      if capacity[:status] == :held,
        do:
          fail!(
            state,
            "#{where} of a finished run (#{snap.status}, #{snap.name}) still holds an outstanding slot " <>
              "#{inspect(capacity)}: attempt #{a.status} check #{inspect(Map.get(a, :reconciliation))} " <>
              "leftover=#{:ets.member(state.ledger, {:leftover, a.attempt_id})} " <>
              "step #{inspect(Map.take(step, [:status, :kind, :operation]))} " <>
              "events #{run_events(state, snap)} " <>
              "attempt #{inspect(Map.drop(a, [:budget, :capacity]), limit: 40)}"
          )

      if capacity[:status] in [:held, :released] and capacity[:reason] != :not_dispatched do
        limit = capacity[:limit_at_admission]

        unless limit in [nil, :null] or (limit >= 1 and MapSet.member?(state.outstanding, limit)),
          do:
            fail!(
              state,
              "#{where} admitted with outstanding #{inspect(capacity)}, limits set #{inspect(state.outstanding)}"
            )
      end
    end
  end

  # Every way to read many runs agrees with each run read on its own. A run that an
  # event or a schedule started late ends first (or is reported as one that never
  # does). In case something still ended meanwhile, the runs must not have moved.
  defp check_reads(state) do
    state = state |> discover() |> settle(1)
    runs = Map.new(snapshots(state), &{&1.workflow_id, &1})
    revisions = fn snaps -> Map.new(snaps, &{&1.workflow_id, &1.revision}) end
    before = :os.system_time(:millisecond) + 1
    range = [created_from_unix_ms: 0, created_before_unix_ms: before]
    by_status = runs |> Map.values() |> Enum.frequencies_by(& &1.status)

    problems =
      read_lists(state, runs, range) ++
        read_totals(state, runs, range, by_status) ++
        read_attention(state) ++
        Enum.flat_map(Map.values(runs), &read_attempts(state, &1)) ++ read_feed(state, runs)

    if problems != [] and revisions.(snapshots(state)) == revisions.(Map.values(runs)),
      do: fail!(state, "reads disagree:\n  " <> Enum.join(Enum.take(problems, 12), "\n  "))
  end

  defp read_lists(state, runs, range) do
    newest =
      pages(
        state,
        &Loom.list(state.i, state.ctx, [order: :created_desc, limit: 7] ++ &1),
        range,
        :workflows
      )

    created = Enum.map(newest, & &1.created_at_unix_ms)

    # The same runs, read page by page without totals.
    paged =
      pages(
        state,
        &Loom.list(state.i, state.ctx, [totals: false, limit: 7] ++ &1),
        range,
        :workflows
      )

    unpaged =
      if Enum.map(paged, & &1.workflow_id) != Enum.map(newest, & &1.workflow_id),
        do: ["the list without totals has other runs"],
        else: []

    rows =
      for row <- newest,
          snap = runs[row.workflow_id],
          key <- [
            :status,
            :name,
            :revision,
            :created_at_unix_ms,
            :finished_at_unix_ms,
            :host_run_id
          ],
          Map.get(row, key) != Map.get(snap || %{}, key),
          do:
            "list row #{row.workflow_id} #{key} #{inspect(Map.get(row, key))}, run #{inspect(snap && Map.get(snap, key))}"

    filtered =
      for {key, values} <- [
            status: Enum.uniq(for {_, s} <- runs, do: s.status),
            name: ["fuzz-shared", "fuzz-child"]
          ],
          value <- values,
          listed =
            pages(
              state,
              &Loom.list(state.i, state.ctx, [order: :created_desc, limit: 50] ++ &1),
              [{key, value} | range],
              :workflows
            ),
          expected = for({id, s} <- runs, Map.get(s, key) == value, do: id),
          Enum.sort(Enum.map(listed, & &1.workflow_id)) != Enum.sort(expected),
          do: "list #{key}=#{value} has #{length(listed)} runs, expected #{length(expected)}"

    same_ids("list", Enum.map(newest, & &1.workflow_id), Map.keys(runs)) ++
      if(created != Enum.sort(created, :desc), do: ["list is not newest first"], else: []) ++
      rows ++ filtered ++ unpaged
  end

  defp read_totals(state, runs, range, by_status) do
    {:ok, all} =
      Reads.read(fn ->
        Loom.aggregate(
          state.i,
          state.ctx,
          range ++ [include_usage: true, include_execution: true]
        )
      end)

    count = fn by -> by |> Enum.reject(fn {_, n} -> n == 0 end) |> Map.new() end
    finished = for {_, s} <- runs, is_integer(s.finished_at_unix_ms), do: s.finished_at_unix_ms
    from = Enum.min(finished, fn -> 0 end)
    bucket = max(1_000, div(Enum.max(finished, fn -> 0 end) - from, 100) + 1)

    {:ok, history} =
      Reads.read(fn ->
        Loom.history(state.i, state.ctx,
          from_unix_ms: from,
          before_unix_ms: from + 110 * bucket,
          bucket_ms: bucket
        )
      end)

    # A reused step shows the attempts of the run it was copied from.
    own =
      for {_, s} <- runs,
          step <- s.steps,
          Map.get(step, :reused) != true,
          a <- step.attempts,
          do: a

    own_count =
      Enum.sum(for {_, s} <- runs, t <- s.steps, Map.get(t, :reused) != true, do: t.attempt_count)

    # Usage is compared when every attempt is shown.
    whole = own_count == length(own)
    used = for a <- own, is_integer(a.budget.usage_microunits), do: a.budget.usage_microunits
    verified = if used == [], do: :null, else: Enum.sum(used)
    corrections = for a <- own, n = Map.get(a.budget, :correction_count, 0), n > 0, do: n

    for {what, got, expected} <- [
          {"aggregate total", all.total, map_size(runs)},
          {"aggregate by_status", count.(all.by_status), by_status},
          {"aggregate attempts", all.usage[:total_attempts], own_count},
          {"aggregate usage",
           if(whole, do: all.usage[:verified_usage_microunits], else: verified), verified},
          {"aggregate corrections",
           if(whole,
             do: {all.usage[:corrected_count], all.usage[:correction_count]},
             else: {length(corrections), Enum.sum(corrections)}
           ), {length(corrections), Enum.sum(corrections)}},
          {"history total", history.summary.total, length(finished)},
          {"history by_status", count.(history.summary.by_status), by_status},
          {"history buckets", Enum.sum(Enum.map(history.buckets, & &1.total)), length(finished)},
          {"history unplaced", history.unplaced_terminal_count, 0}
        ],
        got != expected,
        do: "#{what} #{inspect(got)}, the runs say #{inspect(expected)}"
  end

  # Every run ended and every leftover was settled: nothing needs a person.
  defp read_attention(state) do
    {:ok, attention} = Reads.read(fn -> Loom.attention(state.i, state.ctx, limit: 100) end)

    for issue <- attention.issues, do: "attention still has #{inspect(issue, limit: 20)}"
  end

  # A run read on its own has the last five attempts of each step, and their count.
  defp read_attempts(state, snap) do
    rows =
      pages(
        state,
        &Loom.attempts(state.i, state.ctx, snap.workflow_id, [limit: 9] ++ &1),
        [],
        :rows
      )

    listed = for %{attempt: %{attempt_id: _}} = row <- rows, do: {row.step, row.attempt}

    for step <- snap.steps,
        mine = for({id, a} <- listed, id == step.id, do: {a.attempt_id, a.status}),
        shown = Enum.map(step.attempts, &{&1.attempt_id, &1.status}),
        length(mine) != step.attempt_count or
          Enum.sort(Enum.take(mine, -length(shown))) != Enum.sort(shown),
        do:
          "attempts of #{snap.workflow_id}/#{step.id}: #{inspect(mine)}, the run shows " <>
            "#{inspect(shown)} of #{step.attempt_count}"
  end

  defp read_feed(state, runs) do
    feed = pages(state, &Loom.event_feed(state.i, state.ctx, [limit: 100] ++ &1), [], :entries)
    ids = Enum.map(feed, &{&1.workflow_id, &1.sequence})
    times = Enum.map(feed, & &1.at_unix_ms)

    expected =
      for {id, _} <- runs,
          e <- pages(state, &Loom.events(state.i, state.ctx, id, [limit: 100] ++ &1), [], :events),
          do: {id, e.sequence}

    same_ids("event feed", ids, expected) ++
      if(times != Enum.sort(times, :desc), do: ["event feed is not newest first"], else: [])
  end

  defp same_ids(what, got, expected) do
    for {problem, ids} <- [
          repeated: got -- Enum.uniq(got),
          extra: Enum.uniq(got) -- expected,
          missing: expected -- got
        ],
        ids != [],
        do: "#{what} #{problem}: #{length(ids)} #{inspect(Enum.take(ids, 3))}"
  end

  # Every row of a paged read. Events page by sequence, the rest by cursor.
  defp pages(state, read, options, key, acc \\ []) do
    case Reads.read(fn -> read.(options) end) do
      {:ok, %{^key => rows} = page} ->
        more = Map.get(page, :has_more, Map.get(page, :next_cursor, :null) != :null)
        at = if key == :events, do: :after_sequence, else: :cursor
        next = if more, do: [{at, page.next_cursor}]

        if next,
          do: pages(state, read, Keyword.merge(options, next), key, [rows | acc]),
          else: [rows | acc] |> Enum.reverse() |> Enum.concat()

      other ->
        fail!(state, "paged #{key} #{inspect(options)} returned #{inspect(other, limit: 20)}")
    end
  end

  # Metadata holds what the tester last set for each key it wrote.
  defp check_metadata(state, snaps) do
    for {run, expected} <- state.metadata, snap = snaps[run], snap != nil do
      held = Map.get(snap, :metadata) || %{}

      unless Map.take(held, Map.keys(expected)) == expected and
               Enum.all?(["k1", "k2", "k3"] -- Map.keys(expected), &(not Map.has_key?(held, &1))),
             do: fail!(state, "#{run} metadata is #{inspect(held)}, set #{inspect(expected)}")
    end
  end

  # A completed payment request holds the charge the API made for its key.
  defp check_http(state, snaps) do
    for snap <- Map.values(snaps),
        step <- snap.steps,
        step.status == :completed,
        %{"status" => 200, "body" => %{"key" => _} = body} <- [Map.get(step, :output)] do
      check_provided(state, "#{snap.workflow_id}/#{step.id}", body)
    end
  end

  # Every run a service step called has ended; a completed call holds the
  # callee's charges, as its provider recorded them.
  defp check_services(state, snaps) do
    by_id = Map.new(callees(state, Map.values(snaps)), &{&1.workflow_id, &1})

    for {id, callee} <- by_id, callee.status not in @terminal do
      fail!(state, "service run #{id} is still #{callee.status}")
    end

    for snap <- Map.values(snaps),
        step <- snap.steps,
        Map.get(step, :service) == "fuzz.svc",
        step.status == :completed,
        is_map(step.output) and Map.has_key?(step.output, "service_workflow_id") do
      where = "#{snap.workflow_id}/#{step.id}"
      callee = by_id[step.output["service_workflow_id"]]

      unless callee && callee.status == :completed,
        do:
          fail!(
            state,
            "#{where} completed, its service run is #{inspect(callee && callee.status)}"
          )

      for charge <- get_in(step.output, ["output", "charge", "charges"]) || [] do
        check_provided(state, where, charge)
      end
    end
  end

  # A received message was sent to this run (or, for a reused step, to the run
  # it was copied from), with the value it was sent with.
  defp check_message(state, snap, step, id, value) do
    case state.messages[id] do
      {to, ^value} ->
        lineage = lineage(state, snap.workflow_id)

        unless to in lineage,
          do:
            fail!(
              state,
              "#{snap.workflow_id}/#{step.id} received #{id}, sent to #{to} (lineage #{inspect(lineage)})"
            )

      other ->
        fail!(
          state,
          "#{snap.workflow_id}/#{step.id} received #{id} = #{inspect(value)}, sent #{inspect(other)}"
        )
    end
  end

  ## Bad-deploy recovery

  defp deploy_other(state, bad, id) do
    {:ok, setting} = Reads.worker_build(state.i, state.ctx)

    Loom.set_worker_build(state.i, state.ctx, %{
      command_id: id,
      expected_revision: setting.revision,
      current: if(bad == "b1", do: "b2", else: "b1"),
      ramp: :null,
      reason: "fuzz"
    })
  end

  # One command: top runs the bad build touched are rewound onto the current one,
  # each once. Refused while the bad build is current or ramping, or while no
  # build is current.
  defp recover(state, bad, statuses, limit, id) do
    {:ok, before} = Reads.worker_build(state.i, state.ctx)

    command = %{
      schema_version: 1,
      command_id: id,
      bad_build: bad,
      statuses: statuses,
      limit: limit,
      reason: "fuzz"
    }

    call = fn -> Loom.recover_build(state.i, state.ctx, command) end

    case call.() do
      {:error, %{code: code}} = refused
      when code in [:bad_build_is_current, :bad_build_is_ramping, :current_build_required] ->
        {:ok, now} = Reads.worker_build(state.i, state.ctx)

        why = fn s ->
          case code do
            :bad_build_is_current -> s.current == bad
            :bad_build_is_ramping -> bad in ramp_builds(s)
            :current_build_required -> s.current == :null
          end
        end

        unless why.(before) or why.(now),
          do:
            fail!(
              state,
              "#{id} of #{bad} refused #{code}; builds #{inspect(before)}, then #{inspect(now)}"
            )

        {refused, state}

      {:ok, _} ->
        {result, state} = bulk_done(state, :rewind, command, call)
        for row <- elem(result, 1).results, do: recovered(state, bad, id, row)
        {result, state}

      other ->
        {other, state}
    end
  end

  defp recovered(state, bad, id, %{status: :accepted, workflow_id: from, receipt: receipt}) do
    new = receipt.workflow_id
    {:ok, snap} = Reads.get(state.i, state.ctx, new)

    if snap.worker_build == bad,
      do: fail!(state, "#{id} rewound onto the bad build #{bad}: #{new}")

    unless :ets.insert_new(state.ledger, {{:recovered, bad, from}, new}),
      do: fail!(state, "#{id} recovered #{from} from #{bad} again, as #{new}")

    unless top_run(state, from) == from, do: fail!(state, "#{id} rewound the child #{from} alone")
    :ets.update_counter(state.ledger, {:tally, :recovered}, 1, {nil, 0})
  end

  defp recovered(state, bad, _, %{status: :rejected, code: code, workflow_id: from})
       when code in [:rewind_repeats_uncertain_effect, :definition_paused],
       do: :ets.insert(state.ledger, {{:unrecoverable, bad, from}})

  defp recovered(state, _, id, row), do: fail!(state, "#{id} row #{inspect(row)}")

  defp top_run(state, run) do
    case run_metadata(state, run) do
      %{orchestrated_parent: parent} -> top_run(state, parent)
      _ -> run
    end
  end

  defp run_metadata(state, run) do
    store = :loom_services.store(:loom_instance.options(state.i))
    {:ok, p} = :loom_store.get(store, :projects, run)
    :loom_workflow.metadata(p)
  end

  # Once every run ended, a build turns out bad: commands with a small limit,
  # sent until one returns no rows, reach every run a worker of that build
  # started an attempt in. The recovered runs then finish too.
  defp recover_all(state) do
    bad = Enum.random(["b1", "b2"])
    {:ok, _} = deploy_other(state, bad, "recover-all-good")

    touched =
      for {{:claimed, attempt}, run, ^bad} <-
            :ets.match_object(state.ledger, {{:claimed, :_}, :_, :_}),
          :ets.member(state.ledger, {:started, attempt}),
          uniq: true,
          do: top_run(state, run)

    state = recover_rounds(state, bad, 1)

    for run <- touched,
        not :ets.member(state.ledger, {:recovered, bad, run}),
        not :ets.member(state.ledger, {:unrecoverable, bad, run}),
        # Started again by the run it continued.
        not is_map_key(run_metadata(state, run), :continued_from),
        do: fail!(state, "#{run}, which #{bad} ran, was never recovered")

    settle(state, 1)
  end

  defp recover_rounds(state, _, 200), do: fail!(state, "recovery never ran out of runs")

  defp recover_rounds(state, bad, round) do
    all = [:failed, :completed, :cancelled, :rejected]

    case recover(state, bad, all, 3, "recover-all-#{round}") do
      {{:ok, %{results: rows}}, state} ->
        if Enum.any?(rows, &(&1.status == :accepted)),
          do: recover_rounds(state, bad, round + 1),
          else: state

      {{:error, %{code: :unavailable}}, state} ->
        Process.sleep(100)
        recover_rounds(state, bad, round + 1)

      {other, state} ->
        fail!(state, "recovery round #{round} of #{bad} gave #{inspect(other)}")
    end
  end

  # A run and the runs it was rewound, forked or continued from.
  defp lineage(state, run), do: lineage(state, run, [])

  defp lineage(_state, nil, acc), do: acc

  defp lineage(state, run, acc) do
    if run in acc do
      acc
    else
      {:ok, snap} = Reads.get(state.i, state.ctx, run)

      from =
        case Map.get(snap, :rewound_from) do
          %{workflow_id: w} -> w
          _ -> nil
        end

      lineage(state, from, [run | acc])
    end
  end

  # A run's inbox hands each message out once: no two of its own (not reused)
  # receives got the same message.
  defp check_received_once(state, ops) do
    ops
    |> Enum.filter(fn {_, step, op, _} ->
      Map.get(step, :reused) != true and is_binary(op["message_id"])
    end)
    |> Enum.group_by(fn {snap, _, _, _} -> snap.workflow_id end, fn {_, step, op, _} ->
      {step.id, op["message_id"]}
    end)
    |> Enum.each(fn {run, got} ->
      ids = Enum.map(got, &elem(&1, 1))

      unless length(Enum.uniq(ids)) == length(ids),
        do: fail!(state, "#{run} received a message twice: #{inspect(got)}")
    end)
  end

  # The shared counter, alone in its store (revisions count a store's writes):
  # each write bumped the value by one, so the value is its revision; two runs
  # saw the same value only when they share an ancestor (rewinds or forks
  # reusing the recorded call).
  defp check_counter(state, _snaps, ops) do
    {:ok, held} = Loom.get_memory(state.i, state.ctx, "counter", "count")
    count = if held.value in [nil, :null], do: 0, else: held.value

    unless count == held.revision,
      do: fail!(state, "memory count is #{inspect(held.value)} at revision #{held.revision}")

    seen =
      for {snap, step, %{"op" => "count", "value" => v}, _} <- ops,
          do: {v, snap.workflow_id, step.id}

    for {v, run, step} <- seen, v > count do
      fail!(state, "#{run}/#{step} counted #{v}, past the counter's #{count}")
    end

    for {v, holders} <- Enum.group_by(seen, &elem(&1, 0), &elem(&1, 1)),
        runs = Enum.uniq(holders),
        a <- runs,
        b <- runs,
        a < b,
        # Forks and rewinds of one run may all reuse its recorded write.
        MapSet.disjoint?(MapSet.new(lineage(state, a)), MapSet.new(lineage(state, b))) do
      fail!(state, "unrelated runs #{a} and #{b} both counted #{v}")
    end
  end

  # Journaled scores: a run that is not a copy of another holds one score per
  # score op of its completed agent steps.
  defp check_scores(state, agents) do
    for {snap, def_step, step} <- agents,
        Map.get(snap, :rewound_from) in [nil, :null],
        Map.get(step, :reused) != true do
      planned = Enum.count(def_step.input["plan"], &(&1["op"] == "score"))

      held =
        Enum.count(Map.get(snap, :scores, []), fn sc ->
          sc.name == "quality" and get_in(sc, [:source, :step_id]) == step.id
        end)

      unless held == planned,
        do:
          fail!(
            state,
            "#{snap.workflow_id}/#{step.id} planned #{planned} scores, run holds #{held}: " <>
              inspect(Map.get(snap, :scores))
          )
    end
  end

  defp compensation_finished(state, snaps, run, undo) do
    status = snaps[undo] && snaps[undo].status

    unless status == :completed or
             (status == :cancelled and
                (MapSet.member?(state.cancelled, undo) or
                   :ets.member(state.ledger, {:settle_cancel, undo}))),
           do: fail!(state, "compensation #{undo} of #{run} ended #{inspect(status)}")
  end

  ## Reporting

  # One line per seed, to see that a scenario really exercised the engine.
  defp summary(state) do
    actions =
      state.log
      |> Enum.frequencies_by(fn {_, action, result} -> {action, result} end)
      |> Enum.reject(fn {{_, result}, _} -> result == :skip end)
      |> Enum.sort()
      |> Enum.map_join(" ", fn {{action, result}, n} -> "#{action}:#{result}=#{n}" end)

    snaps = snapshots(state)
    finals = snaps |> Enum.frequencies_by(& &1.status) |> Enum.sort() |> inspect()

    kinds =
      snaps
      |> Enum.frequencies_by(fn s ->
        name = Map.get(s, :name, "?")

        cond do
          name =~ "compensation" -> :saga
          name == "fuzz-child" -> :child
          true -> :top
        end
      end)
      |> Enum.sort()
      |> Enum.map_join(",", fn {k, n} -> "#{k}=#{n}" end)

    cached =
      Enum.count(snaps, fn s ->
        Enum.any?(s.steps, &(Map.get(&1, :cached_from, :null) != :null))
      end)

    ignored = :ets.info(state.crashes, :size)
    by_run = Map.new(snaps, &{&1.workflow_id, &1})
    guarded = length(guarded_attempts(state, by_run, &(&1[:circuit_breaker] == "fuzz-dep")))
    rated = length(guarded_attempts(state, by_run, &(&1[:rate_limits] != nil)))
    {:ok, %{circuit_breakers: [breaker]}} = Reads.circuit_breakers(state.i, state.ctx)

    triggered =
      :ets.match_object(state.ledger, {{:event_run, :_}, :_})
      |> Enum.frequencies_by(fn {_, input} -> input["trigger_id"] end)

    ops =
      for s <- snaps,
          s.status == :completed,
          step <- s.steps,
          is_map(Map.get(step, :output)),
          is_list(step.output["plan"]),
          op <- step.output["plan"],
          op["op"] in ~w(par jmap until event waitpoint request spawn fan) do
        op["op"]
      end
      |> Enum.frequencies()
      |> Enum.sort()
      |> Enum.map_join(",", fn {k, n} -> "#{k}=#{n}" end)

    loops =
      for {run, d} <- state.defs,
          %{kind: :loop} = l <- d.steps,
          snap <- [by_run[run]],
          snap != nil,
          step <- snap.steps,
          step.id == l.id,
          do: step.status

    calls = length(callees(state, snaps))

    IO.puts(
      "seed #{state.seed}: #{map_size(state.runs)} runs (#{kinds}) cached=#{cached} ops=[#{ops}] " <>
        "flow=#{inspect(Process.get(:fuzz_flow))} " <>
        "loops=#{Enum.count(loops, &(&1 == :completed))}/#{length(loops)} services=#{calls} " <>
        "leftovers=#{length(:ets.match_object(state.ledger, {{:leftover, :_}}))} " <>
        "streamed=#{tally(state, :streamed)} step_replays=#{tally(state, :step_replays)} " <>
        "recovered=#{tally(state, :recovered)} " <>
        "recovery=#{state.spec[:restart_recovery]} #{finals} " <>
        "guarded=#{guarded} opened=#{breaker.opened_count} rated=#{rated} " <>
        "events=#{map_size(state.events)} gold=#{triggered["t-gold"] || 0} " <>
        "batches=#{triggered["t-batch"] || 0} reports=#{ignored} | #{actions}"
    )
  end

  defp summarize({:ok, _}), do: :ok
  defp summarize({:error, %{code: code}}), do: code
  defp summarize(other), do: other

  defp fail!(state, message) do
    trail =
      state.log
      |> Enum.take(25)
      |> Enum.reverse()
      |> Enum.map_join("\n", fn {n, action, result} ->
        "  #{n}. #{action} -> #{inspect(result)}"
      end)

    flunk("seed #{state.seed}: #{message}\nlast actions:\n#{trail}")
  end
end
