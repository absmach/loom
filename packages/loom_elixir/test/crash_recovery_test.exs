# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomCrashRecoveryTest do
  # Each feature, with its instance restarted at the moment it is most exposed:
  # nothing is lost, nothing runs twice, and the run finishes. Needs durable
  # storage (PostgreSQL); time is real, so durations are short.
  use ExUnit.Case, async: false
  @moduletag :postgres

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # Counts each run of a named step in the test's table, then completes, or
  # fails for good when the run input names it in "fail".
  defmodule Work do
    @behaviour Loom.Operation
    def execute(envelope, %{counts: counts}) do
      # An undo step's input is the undo record; its own input names it.
      step = envelope.input["step"]
      name = step["name"] || get_in(step, ["input", "name"])
      :ets.update_counter(counts, name, 1, {name, 0})

      if is_binary(name) and envelope.input["workflow"]["fail"] == name do
        Loom.Operation.result(envelope, :failed, %{"reason" => "declined"},
          retryable: false,
          receipt_ref: "r"
        )
      else
        Loom.Operation.result(envelope, :completed, %{"done" => name}, receipt_ref: "r")
      end
    end
  end

  # Returns the items a fan-out step maps over.
  defmodule Source do
    @behaviour Loom.Operation
    def execute(envelope, _),
      do: Loom.Operation.result(envelope, :completed, %{"docs" => ["a", "b", "c"]})
  end

  # One turn of a session that continues as new until turn 3. The first
  # attempt of turn 2 hangs after its journaled reply, so a restart finds it
  # running.
  defmodule Session do
    @behaviour Loom.Operation
    def execute(envelope, %{counts: counts} = options) do
      turn = envelope.input["workflow"]["turn"]

      {:ok, _} =
        Loom.Journal.step(options, "reply/#{turn}", :read_only, fn ->
          :ets.update_counter(counts, "reply/#{turn}", 1, {"reply/#{turn}", 0})
          {:ok, %{"turn" => turn}}
        end)

      if turn == 2 and envelope.generation == 1, do: Process.sleep(:infinity)

      if turn < 3,
        do: Loom.Journal.continue_as_new(options, %{"turn" => turn + 1}),
        else: Loom.Operation.result(envelope, :completed, %{"final" => turn})
    end
  end

  # Creates a waitpoint token and waits for it.
  defmodule Approval do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      {:ok, token} = Loom.Journal.create_waitpoint(options, "link", "approved")
      send(owner, {:token, token, envelope.generation})

      case Loom.Journal.wait(options, "approval", "approved", 60_000) do
        {:ok, value} -> Loom.Operation.result(envelope, :completed, %{"decision" => value})
        :timeout -> Loom.Operation.result(envelope, :completed, %{"decision" => "timeout"})
      end
    end
  end

  # A chat session: receives messages until "bye".
  defmodule Chat do
    @behaviour Loom.Operation
    def execute(envelope, options), do: loop(envelope, options, 1, [])

    defp loop(envelope, options, n, heard) do
      case Loom.Journal.receive_message(options, "m#{n}", 60_000) do
        {:ok, %{"value" => "bye"}} ->
          Loom.Operation.result(envelope, :completed, %{"heard" => Enum.reverse(heard)})

        {:ok, %{"value" => value}} ->
          loop(envelope, options, n + 1, [value | heard])
      end
    end
  end

  # Hangs on every attempt; only a step timeout ends it.
  defmodule Stuck do
    @behaviour Loom.Operation
    def execute(_envelope, %{counts: counts}) do
      :ets.update_counter(counts, "stuck", 1, {"stuck", 0})
      Process.sleep(:infinity)
    end
  end

  # Waits for the first of an approval signal or this order's payment event.
  defmodule Either do
    @behaviour Loom.Operation
    def execute(envelope, %{counts: counts} = options) do
      order = envelope.input["workflow"]["order"]

      {:ok, name, _} =
        Loom.Journal.wait_any(
          options,
          "either",
          %{
            "approved" => {:signal, "approved"},
            "reply" => :message,
            "paid" => {:event, "order.paid", [%{path: ["order"], equals: order}]}
          },
          600_000
        )

      :ets.update_counter(counts, "either", 1, {"either", 0})
      Loom.Operation.result(envelope, :completed, %{"won" => name})
    end
  end

  # Spawns a child that sleeps, then waits for it or a "stop" signal.
  defmodule Watcher do
    @behaviour Loom.Operation
    def execute(envelope, %{counts: counts} = options) do
      {:ok, _} = Loom.Journal.spawn(options, "kid", "napper-child", %{})

      {:ok, name, _} =
        Loom.Journal.wait_any(
          options,
          "watch",
          %{"done" => {:child, "kid"}, "stop" => {:signal, "stop"}},
          600_000
        )

      :ets.update_counter(counts, "watched", 1, {"watched", 0})
      Loom.Operation.result(envelope, :completed, %{"won" => name})
    end
  end

  # Sleeps in code for ten minutes, then completes.
  defmodule Napper do
    @behaviour Loom.Operation
    def execute(envelope, %{counts: counts} = options) do
      :ok = Loom.Journal.sleep(options, "nap", 600_000)
      :ets.update_counter(counts, "napped", 1, {"napped", 0})
      Loom.Operation.result(envelope, :completed, %{})
    end
  end

  # A paid step: reports 10 microunits of verified usage.
  defmodule Paid do
    @behaviour Loom.Operation
    def execute(envelope, %{counts: counts}) do
      :ets.update_counter(counts, "paid", 1, {"paid", 0})

      Loom.Operation.result(envelope, :completed, %{},
        usage_microunits: 10,
        receipt_ref: "verified-usage"
      )
    end
  end

  # A notification receiver that is down for its first `down` deliveries.
  defmodule Receiver do
    @behaviour Loom.Notifier
    def notify(package, %{owner: owner, counts: counts, down: down}) do
      calls = :ets.update_counter(counts, :deliveries, 1, {:deliveries, 0})
      send(owner, {:notified, package.notification_id, package.attempt})
      if calls <= down, do: {:error, :receiver_down}, else: {:ok, %{receipt_ref: "rcpt-#{calls}"}}
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "crash"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 16,
    max_attempts: 3,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    counts = :ets.new(:counts, [:public, :set])
    options = %{counts: counts, owner: self()}
    work = %{module: Work, options: options, effect: :idempotent_mutation}

    spec = [
      id: Loom.PostgresTestStorage.id(),
      storage: Loom.PostgresTestStorage.storage(),
      authorization: %{module: Policy, options: %{}},
      circuit_breakers: %{"dep" => %{failure_threshold: 2, open_ms: 600_000}},
      rate_limits: %{"api" => %{limit: 1, period_ms: 600_000}},
      services: %{
        "billing.slow" => %{
          scope: %{application: "billing", resource: "payments", tenant: :caller},
          actor: %{id: "svc-billing", authority_ref: "billing"},
          definition:
            new("crash-callee") |> Loom.Workflow.sleep("nap", 1_500) |> work("charge", ["nap"])
        }
      },
      operations: %{
        {"work", "1"} => work,
        {"undo", "1"} => work,
        {"source", "1"} => %{module: Source, options: %{}, effect: :read_only},
        {"session", "1"} => %{
          module: Session,
          options: options,
          effect: :read_only,
          journaled: true
        },
        {"approval", "1"} => %{
          module: Approval,
          options: options,
          effect: :read_only,
          journaled: true
        },
        {"chat", "1"} => %{module: Chat, options: %{}, effect: :read_only, journaled: true},
        {"stuck", "1"} => %{module: Stuck, options: options, effect: :read_only, journaled: true},
        {"look", "1"} => %{module: Work, options: options, effect: :read_only},
        {"watcher", "1"} => %{
          module: Watcher,
          options: options,
          effect: :read_only,
          journaled: true
        },
        {"either", "1"} => %{
          module: Either,
          options: options,
          effect: :read_only,
          journaled: true
        },
        {"napper", "1"} => %{
          module: Napper,
          options: options,
          effect: :read_only,
          journaled: true
        }
      }
    ]

    %{spec: spec, counts: counts, i: start(spec)}
  end

  defp start(spec), do: start_supervised!(Supervisor.child_spec({Loom, spec}, id: :loom))

  defp restart(spec) do
    :ok = stop_supervised(:loom)
    start(spec)
  end

  defp new(name),
    do: Loom.Workflow.new(name, definition_version: "1", policy_version: "1", limits: @limits)

  defp work(d, id, deps \\ [], opts \\ []),
    do:
      Loom.Workflow.operation(
        d,
        id,
        "work",
        "1",
        [input: %{"name" => id}, dependencies: deps] ++ opts
      )

  defp submit(i, definition, id, input \\ %{}) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, input))

    run
  end

  defp count(c, name) do
    case :ets.lookup(c.counts, name) do
      [{_, n}] -> n
      [] -> 0
    end
  end

  defp await(i, run, status),
    do: Loom.Testing.await_status(i, @context, run, status, timeout: 20_000)

  # Polls until `fun` returns a truthy value.
  defp eventually(fun, tries \\ 400) do
    Enum.find_value(1..tries, fn _ -> fun.() || (Process.sleep(25) && nil) end) ||
      flunk("condition never held")
  end

  defp step_status(i, run, id) do
    case Loom.get(i, @context, run) do
      {:ok, s} -> Enum.find_value(s.steps, &(&1.id == id && &1.status))
      _ -> nil
    end
  end

  defp list(i, search) do
    {:ok, %{workflows: rows}} = Loom.list(i, @context, search: search)
    rows
  end

  test "a sleeping run wakes after a restart and finishes once", c do
    d =
      new("sleeper")
      |> work("a")
      |> Loom.Workflow.sleep("pause", 1_500, dependencies: ["a"])
      |> work("b", ["pause"])

    run = submit(c.i, d, "sleep")
    eventually(fn -> step_status(c.i, run, "pause") == :sleeping end)

    i = restart(c.spec)
    {:ok, _} = await(i, run, :completed)
    assert {count(c, "a"), count(c, "b")} == {1, 1}
  end

  defp reschedule(i, run, step, timer) do
    {:ok, %{deadline_unix_ms: at}} =
      Loom.reschedule_timer(
        i,
        @context,
        Map.merge(
          %{
            command_id: "move-#{System.unique_integer([:positive])}",
            workflow_id: run,
            step_id: step,
            reason: "test"
          },
          timer
        )
      )

    at
  end

  test "a wait for a child run's finish takes it after a restart", c do
    child = new("napper-child") |> Loom.Workflow.sleep("nap", 2_000)

    d =
      new("watch")
      |> Loom.Workflow.operation("watch", "watcher", "1",
        spawn: %{max_children: 1, definitions: [%{name: "napper-child", definition: child}]}
      )

    run = submit(c.i, d, "watch")
    eventually(fn -> step_status(c.i, run, "watch") == :waiting_signal end)

    i = restart(c.spec)
    {:ok, done} = await(i, run, :completed)
    assert hd(done.steps).output == %{"won" => "done"}
    assert count(c, "watched") == 1
  end

  test "a wait for the first of a signal or an event takes either after a restart", c do
    d = new("either") |> Loom.Workflow.operation("wait", "either", "1")
    by_event = submit(c.i, d, "either-event", %{"order" => "o1"})
    by_signal = submit(c.i, d, "either-signal", %{"order" => "o2"})
    by_message = submit(c.i, d, "either-message", %{"order" => "o3"})
    eventually(fn -> step_status(c.i, by_event, "wait") == :waiting_signal end)
    eventually(fn -> step_status(c.i, by_signal, "wait") == :waiting_signal end)
    eventually(fn -> step_status(c.i, by_message, "wait") == :waiting_signal end)

    i = restart(c.spec)

    # Sent at once, too: queued, and taken when the step is reattached.
    {:ok, _} =
      Loom.send_message(i, @context, %{workflow_id: by_message, message_id: "m1", value: "hi"})

    # Published at once: the run's coordinator may not be up yet. The event is
    # then held for the step, which takes it when it is reattached.
    {:ok, _} =
      Loom.publish_event(i, @context, %{
        schema_version: 1,
        event_id: "paid-o1",
        type: "order.paid",
        payload: %{"order" => "o1"}
      })

    eventually(fn ->
      {:ok, waiting} = Loom.get(i, @context, by_signal)

      match?(
        {:ok, _},
        Loom.signal(i, @context, %{
          schema_version: 1,
          command_id: "approve-o2",
          workflow_id: by_signal,
          expected_revision: waiting.revision,
          step_id: "wait",
          signal_name: "approved",
          value: true
        })
      )
    end)

    {:ok, e} = await(i, by_event, :completed)
    {:ok, s} = await(i, by_signal, :completed)
    assert hd(e.steps).output == %{"won" => "paid"}
    assert hd(s.steps).output == %{"won" => "approved"}
    {:ok, m} = await(i, by_message, :completed)
    assert hd(m.steps).output == %{"won" => "reply"}
    assert count(c, "either") == 3
  end

  test "a run paused at a breakpoint stays paused across a restart, then runs the step once", c do
    d = new("breakpoint") |> work("a") |> work("b", ["a"])

    {:ok, %{workflow_id: run}} =
      Loom.submit(
        c.i,
        @context,
        Loom.Workflow.submission(d, "bp", "bp", %{}, breakpoints: [%{step_id: "b"}])
      )

    eventually(fn -> match?({:ok, %{status: :paused}}, Loom.get(c.i, @context, run)) end)

    i = restart(c.spec)
    Process.sleep(500)

    assert {:ok, %{status: :paused, pause: %{breakpoint: %{step_id: "b"}}}} =
             Loom.get(i, @context, run)

    assert count(c, "b") == 0

    eventually(fn ->
      match?(
        {:ok, _},
        Loom.unpause(i, @context, %{
          schema_version: 1,
          command_id: "go",
          workflow_id: run,
          reason: "ok"
        })
      )
    end)

    {:ok, _} = await(i, run, :completed)
    assert {count(c, "a"), count(c, "b")} == {1, 1}
  end

  test "a sleep moved earlier wakes at its new time after a restart", c do
    d = new("moved-sleep") |> Loom.Workflow.sleep("pause", 600_000) |> work("b", ["pause"])
    run = submit(c.i, d, "moved-sleep")
    eventually(fn -> step_status(c.i, run, "pause") == :sleeping end)
    at = reschedule(c.i, run, "pause", %{delay_ms: 1_500})

    i = restart(c.spec)
    # Ten minutes away by its own time: only the moved time ends it within the wait.
    {:ok, done} = await(i, run, :completed)
    woke = Enum.find(done.steps, &(&1.id == "pause")).output["woke_at_unix_ms"]
    assert woke >= at
    assert count(c, "b") == 1
  end

  test "a wait given more time does not time out at its old time after a restart", c do
    d =
      new("moved-wait")
      |> Loom.Workflow.wait("review", "go", 1_000, [], on_timeout: :continue)
      |> work("b", ["review"])

    run = submit(c.i, d, "moved-wait")
    eventually(fn -> step_status(c.i, run, "review") == :waiting_signal end)
    later = reschedule(c.i, run, "review", %{delay_ms: 60_000})

    i = restart(c.spec)
    Process.sleep(2_000)
    {:ok, s} = Loom.get(i, @context, run)
    assert %{status: :waiting_signal, wait_deadline_unix_ms: ^later} = hd(s.steps)

    eventually(fn ->
      match?(
        {:ok, _},
        Loom.reschedule_timer(i, @context, %{
          command_id: "now",
          workflow_id: run,
          step_id: "review",
          delay_ms: 0,
          reason: "test"
        })
      )
    end)

    {:ok, done} = await(i, run, :completed)
    assert hd(done.steps).output == %{"timed_out" => true}
    assert count(c, "b") == 1
  end

  test "a journaled sleep moved earlier resumes at its new time after a restart", c do
    d = new("moved-nap") |> Loom.Workflow.operation("nap", "napper", "1")
    run = submit(c.i, d, "moved-nap")
    eventually(fn -> step_status(c.i, run, "nap") == :sleeping end)
    at = reschedule(c.i, run, "nap", %{delay_ms: 1_500})

    i = restart(c.spec)
    {:ok, s} = Loom.get(i, @context, run)
    assert hd(s.steps).yield.deadline_unix_ms == at
    {:ok, _} = await(i, run, :completed)
    assert count(c, "napped") == 1
  end

  test "a run waiting for a signal takes it after a restart", c do
    d =
      new("waiter")
      |> work("a")
      |> Loom.Workflow.wait("review", "go", 60_000, ["a"])
      |> work("b", ["review"])

    run = submit(c.i, d, "wait")
    eventually(fn -> step_status(c.i, run, "review") == :waiting_signal end)

    i = restart(c.spec)

    # Recovery saves the run once more after the restart; a signal sent with an
    # older revision is refused with stale_revision and sent again, as a client would.
    eventually(fn ->
      {:ok, waiting} = Loom.get(i, @context, run)

      case Loom.signal(i, @context, %{
             schema_version: 1,
             command_id: "go",
             workflow_id: run,
             expected_revision: waiting.revision,
             step_id: "review",
             signal_name: "go",
             value: %{"ok" => true}
           }) do
        {:ok, _} -> true
        {:error, %{code: :stale_revision}} -> false
      end
    end)

    {:ok, _} = await(i, run, :completed)
    assert {count(c, "a"), count(c, "b")} == {1, 1}
  end

  test "a parent waiting on a child finishes after a restart, each step once", c do
    child = new("crash-child") |> Loom.Workflow.sleep("nap", 1_500) |> work("k", ["nap"])

    d =
      new("crash-parent")
      |> work("a")
      |> Loom.Workflow.child("c", child, %{}, ["a"])
      |> work("b", ["c"])

    run = submit(c.i, d, "child")
    eventually(fn -> match?([_], list(c.i, "crash-child")) end)

    i = restart(c.spec)
    {:ok, _} = await(i, run, :completed)
    assert {count(c, "a"), count(c, "k"), count(c, "b")} == {1, 1, 1}
    assert length(list(i, "crash-child")) == 1
  end

  test "a fan-out finishes after a restart with each item run once", c do
    item = new("crash-item") |> Loom.Workflow.sleep("nap", 1_500) |> work("item", ["nap"])

    d =
      new("crash-fan")
      |> Loom.Workflow.operation("source", "source", "1")
      |> Loom.Workflow.map("fan", item, {"source", ["docs"]}, max_items: 4)

    run = submit(c.i, d, "fan")
    eventually(fn -> length(list(c.i, "crash-item")) == 3 end)

    i = restart(c.spec)
    {:ok, _} = await(i, run, :completed)
    assert count(c, "item") == 3
    assert length(list(i, "crash-item")) == 3
  end

  test "a run that failed just before a restart is compensated exactly once", c do
    undo = %{operation: "undo", operation_version: "1", input: %{"name" => "undo"}}
    d = new("crash-order") |> work("reserve", [], compensate: undo) |> work("ship", ["reserve"])
    run = submit(c.i, d, "saga", %{"fail" => "ship"})
    {:ok, _} = await(c.i, run, :failed)

    # The compensation run starts when its notification is delivered: maybe
    # before this restart, maybe after.
    i = restart(c.spec)
    {:ok, failed} = Loom.get(i, @context, run)
    %{workflow_id: undo_run} = failed.compensation
    eventually(fn -> match?({:ok, _}, Loom.get(i, @context, undo_run)) end)
    {:ok, _} = await(i, undo_run, :completed)

    Process.sleep(500)
    assert count(c, "undo") == 1
    assert length(list(i, "crash-order.compensation")) == 1
  end

  test "a run continuing as new finishes the chain once after a restart mid-turn", c do
    d = new("crash-session") |> Loom.Workflow.operation("turn", "session", "1")
    first = submit(c.i, d, "session", %{"turn" => 1})
    # Restart once turn 2's call is recorded (a call whose result was not yet
    # recorded is, correctly, made again by the replacement attempt).
    eventually(fn ->
      Enum.any?(list(c.i, "crash-session"), fn row ->
        case Loom.journal(c.i, @context, row.workflow_id, "turn") do
          {:ok, %{entries: entries}} ->
            Enum.any?(entries, &(&1.key == "reply/2" and &1.status == :completed))

          _ ->
            false
        end
      end)
    end)

    i = restart(c.spec)

    eventually(fn ->
      Enum.any?(
        list(i, "crash-session"),
        &(&1.status == :completed and &1.continued_from != :null and
            match?(
              {:ok, %{steps: [%{output: %{"final" => 3}}]}},
              Loom.get(i, @context, &1.workflow_id)
            ))
      )
    end)

    assert length(list(i, "crash-session")) == 3
    assert {count(c, "reply/1"), count(c, "reply/2"), count(c, "reply/3")} == {1, 1, 1}
    {:ok, done} = Loom.get(i, @context, first)
    assert done.status == :completed
  end

  test "an interval schedule keeps firing after a restart without repeating a slot", c do
    d = new("crash-tick") |> work("tick")

    command =
      Loom.Schedule.create(d, "tick", "create-tick", %{},
        interval_ms: 1_000,
        start_at_unix_ms: System.system_time(:millisecond) + 300,
        misfire: :coalesce,
        misfire_grace_ms: 500,
        enabled: true,
        reason: "crash test"
      )

    {:ok, _} = Loom.create_schedule(c.i, @context, command)

    history = fn i ->
      {:ok, %{occurrences: o}} = Loom.schedule_history(i, @context, "tick")
      o
    end

    eventually(fn -> length(history.(c.i)) >= 2 end)

    i = restart(c.spec)
    before = length(history.(i))
    eventually(fn -> length(history.(i)) >= before + 2 end)

    {:ok, _} =
      Loom.set_schedule(
        i,
        @context,
        Loom.Schedule.change(elem(Loom.schedule(i, @context, "tick"), 1), "stop", false, "done")
      )

    occurrences = history.(i)
    slots = Enum.map(occurrences, & &1.scheduled_for_unix_ms)
    assert slots == Enum.uniq(slots)
    accepted = for %{status: :accepted, workflow_id: id} <- occurrences, do: id
    assert accepted == Enum.uniq(accepted)
    for id <- accepted, do: assert({:ok, _} = await(i, id, :completed))
    assert count(c, "tick") == length(accepted)
  end

  test "an opened circuit breaker stays open across a restart", c do
    {:ok, _} =
      Loom.set_circuit_breaker(c.i, @context, %{
        command_id: "open-dep",
        circuit_breaker: "dep",
        state: :open,
        reason: "provider incident"
      })

    i = restart(c.spec)
    {:ok, %{circuit_breakers: breakers}} = Loom.circuit_breakers(i, @context)
    assert %{state: :open} = Enum.find(breakers, &(&1.name == "dep"))
  end

  test "a waitpoint token completes its step after a restart", c do
    d = new("crash-approval") |> Loom.Workflow.operation("approve", "approval", "1")
    run = submit(c.i, d, "approval")
    assert_receive {:token, "wp_" <> _ = token, 1}, 5_000
    eventually(fn -> step_status(c.i, run, "approve") == :waiting_signal end)

    i = restart(c.spec)
    eventually(fn -> match?({:ok, _}, Loom.complete_waitpoint(i, token, %{"by" => "alice"})) end)
    {:ok, done} = await(i, run, :completed)
    assert hd(done.steps).output == %{"decision" => %{"by" => "alice"}}
    assert {:error, _} = Loom.complete_waitpoint(i, token, %{"by" => "mallory"})
  end

  test "a chat agent keeps its inbox and history across a restart", c do
    d = new("crash-chat") |> Loom.Workflow.operation("agent", "chat", "1")
    run = submit(c.i, d, "chat")

    send = fn i, id, value ->
      Loom.send_message(i, @context, %{workflow_id: run, message_id: id, value: value})
    end

    {:ok, _} = send.(c.i, "1", "hello")
    eventually(fn -> step_status(c.i, run, "agent") == :waiting_signal end)

    i = restart(c.spec)
    # Sent while the instance restarts, and repeated: kept once, in order.
    eventually(fn -> match?({:ok, _}, send.(i, "2", "again")) end)
    {:ok, _} = send.(i, "2", "again")
    {:ok, _} = send.(i, "3", "bye")
    {:ok, done} = await(i, run, :completed)
    assert hd(done.steps).output == %{"heard" => ["hello", "again"]}
  end

  test "an event trigger survives a restart and starts one run per event", c do
    d = new("crash-triggered") |> work("echo")

    {:ok, _} =
      Loom.create_event_trigger(
        c.i,
        @context,
        Loom.EventTrigger.create(d, "on-order", "create-on-order", "order.paid", reason: "test")
      )

    i = restart(c.spec)

    publish = fn ->
      Loom.publish_event(i, @context, %{event_id: "e1", type: "order.paid", payload: %{}})
    end

    {:ok, first} = publish.()
    {:ok, again} = publish.()
    assert first == again
    eventually(fn -> count(c, "echo") == 1 end)
    Process.sleep(300)
    assert count(c, "echo") == 1
    assert length(list(i, "crash-triggered")) == 1
  end

  test "a rate limiter's used units survive a restart", c do
    d = new("crash-limited") |> work("call", [], rate_limits: [%{limiter: "api"}])
    first = submit(c.i, d, "limited-1")
    {:ok, _} = await(c.i, first, :completed)

    i = restart(c.spec)
    second = submit(i, d, "limited-2")
    Process.sleep(1_000)
    {:ok, waiting} = Loom.get(i, @context, second)
    assert %{status: :ready, rate_limited: %{limiters: ["api"]}} = hd(waiting.steps)
    assert count(c, "call") == 1
  end

  test "a step timeout still ends a hung step after a restart", c do
    d = new("crash-stuck") |> Loom.Workflow.operation("step", "stuck", "1", timeout_ms: 1_500)
    run = submit(c.i, d, "stuck")
    eventually(fn -> count(c, "stuck") == 1 end)

    i = restart(c.spec)
    # The replacement hangs too; its timeout must still fire and settle the step.
    eventually(fn -> step_status(i, run, "step") in [:failed, :uncertain] end, 800)
    {:ok, snapshot} = Loom.get(i, @context, run)
    assert snapshot.status in [:failed, :suspended]
    assert count(c, "stuck") <= @limits.max_attempts
  end

  test "a run held by a paused definition stays held across a restart", c do
    d = new("crash-paused") |> work("held")
    {:ok, current} = Loom.definition_pause(c.i, @context, "crash-paused")

    {:ok, _} =
      Loom.set_definition_pause(c.i, @context, %{
        command_id: "pause",
        name: "crash-paused",
        expected_revision: current.revision,
        paused: true,
        reason: "maintenance"
      })

    run = submit(c.i, d, "paused")
    i = restart(c.spec)
    Process.sleep(500)
    assert count(c, "held") == 0
    {:ok, paused} = Loom.definition_pause(i, @context, "crash-paused")
    assert paused.paused

    {:ok, _} =
      Loom.set_definition_pause(i, @context, %{
        command_id: "resume",
        name: "crash-paused",
        expected_revision: paused.revision,
        paused: false,
        reason: "done"
      })

    {:ok, _} = await(i, run, :completed)
    assert count(c, "held") == 1
  end

  test "a service call in flight finishes after a restart, the callee once", c do
    d =
      new("crash-caller")
      |> work("quote")
      |> Loom.Workflow.service("pay", "billing.slow", dependencies: ["quote"])

    run = submit(c.i, d, "caller")
    eventually(fn -> step_status(c.i, run, "pay") not in [nil, :waiting_dependencies, :ready] end)

    i = restart(c.spec)
    {:ok, done} = await(i, run, :completed)
    assert {count(c, "quote"), count(c, "charge")} == {1, 1}
    assert %{"service_workflow_id" => _} = Enum.find(done.steps, &(&1.id == "pay")).output
  end

  test "a backfill accepted just before a restart runs each slot once", c do
    hour = 3_600_000
    start = div(System.system_time(:millisecond), hour) * hour - 10 * hour
    d = new("crash-report") |> work("report")

    command =
      Loom.Schedule.create(d, "hourly", "create-hourly", %{},
        interval_ms: hour,
        start_at_unix_ms: start,
        misfire: :skip,
        misfire_grace_ms: 1000,
        reason: "Hourly report"
      )

    {:ok, _} = Loom.create_schedule(c.i, @context, command)
    {:ok, snapshot} = Loom.schedule(c.i, @context, "hourly")

    {:ok, %{slots: 5}} =
      Loom.backfill_schedule(
        c.i,
        @context,
        Loom.Schedule.backfill(snapshot, "b1", start, start + 5 * hour, "Rebuild")
      )

    i = restart(c.spec)

    history = fn ->
      {:ok, %{occurrences: o}} = Loom.schedule_history(i, @context, "hourly")
      o
    end

    eventually(fn ->
      length(history.()) == 5 and Enum.all?(history.(), &(&1.status == :accepted))
    end)

    for %{workflow_id: run} <- history.(), do: {:ok, _} = await(i, run, :completed)
    slots = Enum.map(history.(), & &1.scheduled_for_unix_ms)
    assert slots == Enum.map(0..4, &(start + &1 * hour))
    assert count(c, "report") == 5
  end

  test "a held run past its ttl still expires after a restart", c do
    {:ok, current} = Loom.definition_pause(c.i, @context, "crash-ttl")

    {:ok, _} =
      Loom.set_definition_pause(c.i, @context, %{
        command_id: "pause",
        name: "crash-ttl",
        expected_revision: current.revision,
        paused: true,
        reason: "maintenance"
      })

    d = new("crash-ttl") |> work("never")

    {:ok, %{workflow_id: run}} =
      Loom.submit(c.i, @context, Loom.Workflow.submission(d, "ttl", "ttl", %{}, ttl_ms: 1_500))

    i = restart(c.spec)
    {:ok, done} = await(i, run, :cancelled)
    assert done.expired
    assert count(c, "never") == 0
  end

  test "a rewind accepted just before a restart reruns only the chosen steps", c do
    d = new("crash-rewind") |> work("a") |> work("b", ["a"]) |> work("c", ["b"])
    run = submit(c.i, d, "rewind")
    {:ok, _} = await(c.i, run, :completed)

    {:ok, %{workflow_id: again}} =
      Loom.rewind(c.i, @context, %{
        schema_version: 1,
        command_id: "again",
        workflow_id: run,
        step_id: "b"
      })

    i = restart(c.spec)
    {:ok, _} = await(i, again, :completed)
    assert {count(c, "a"), count(c, "b"), count(c, "c")} == {1, 2, 2}

    assert {:ok, %{workflow_id: ^again}} =
             Loom.rewind(i, @context, %{
               schema_version: 1,
               command_id: "again",
               workflow_id: run,
               step_id: "b"
             })
  end

  test "a cached step result is served after a restart", c do
    d =
      new("crash-cache")
      |> Loom.Workflow.operation("look", "look", "1",
        input: %{"name" => "look"},
        cache: %{ttl_ms: 60_000}
      )

    {:ok, _} = await(c.i, submit(c.i, d, "cache-1"), :completed)

    i = restart(c.spec)
    {:ok, done} = await(i, submit(i, d, "cache-2"), :completed)
    assert count(c, "look") == 1
    assert %{cached_from: %{workflow_id: _}} = hd(done.steps)
  end

  test "a bulk cancel just before a restart keeps its result and cancels every run", c do
    d = new("crash-bulk") |> Loom.Workflow.wait("hold", "go", 600_000)
    runs = for n <- 1..5, do: submit(c.i, d, "bulk-#{n}")

    snapshots =
      for run <- runs do
        eventually(fn -> step_status(c.i, run, "hold") == :waiting_signal end)
        {:ok, s} = Loom.get(c.i, @context, run)
        s
      end

    command = Loom.Workflow.bulk_cancellation(snapshots, "bulk-stop", "maintenance")
    {:ok, result} = Loom.bulk_cancel(c.i, @context, command)

    i = restart(c.spec)
    for run <- runs, do: {:ok, _} = await(i, run, :cancelled)
    assert {:ok, after_restart} = Loom.bulk_result(i, @context, "bulk-stop")
    assert after_restart.counts == result.counts or after_restart.status == :complete
    assert {:ok, replay} = Loom.bulk_cancel(i, @context, command)
    assert replay.command_id == "bulk-stop"
  end

  test "a notification that failed before a restart is delivered once after it", c do
    notification = %{
      types: [:run_failed],
      adapter: Receiver,
      adapter_options: %{owner: self(), counts: c.counts, down: 1},
      retry_delay_ms: 1_500
    }

    spec = c.spec ++ [notification: notification]
    i = restart(spec)
    run = submit(i, new("crash-notify") |> work("bad"), "notify", %{"fail" => "bad"})
    assert_receive {:notified, id, 1}, 5_000
    eventually(fn -> match?(%{retried: 1}, Loom.Notifier.status(i)) end)

    # The receiver was down; the retry is due after the restart.
    i = restart(spec)
    assert_receive {:notified, ^id, 2}, 10_000
    refute_receive {:notified, _, _}, 2_000
    assert %{delivered: 1} = Loom.Notifier.status(i)
    {:ok, %{status: :failed}} = Loom.get(i, @context, run)
  end

  test "spend recorded before a restart still counts against the budget", c do
    paid = %{
      module: Paid,
      options: %{counts: c.counts},
      effect: :read_only,
      reserve_microunits: 10
    }

    # A budget seeds a new instance once (later boot values do not change it),
    # so this instance has it from its first start.
    spec =
      Keyword.update!(c.spec, :operations, &Map.put(&1, {"paid", "1"}, paid))
      |> Keyword.put(:id, Loom.PostgresTestStorage.id())
      |> Kernel.++(budget_microunits: 20)

    i = restart(spec)

    d =
      Loom.Workflow.new("crash-paid",
        definition_version: "1",
        policy_version: "1",
        limits: %{@limits | max_cost_microunits: 100}
      )
      |> Loom.Workflow.operation("pay", "paid", "1")

    for n <- 1..2, do: {:ok, _} = await(i, submit(i, d, "paid-#{n}"), :completed)

    i = restart(spec)
    {:ok, denied} = await(i, submit(i, d, "paid-3"), :failed)

    assert [%{budget: %{status: :denied, reason: :instance_budget_exhausted}}] =
             hd(denied.steps).attempts

    assert count(c, "paid") == 2
  end

  test "a budget added to the configuration later is not applied, and the host is told", c do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        i = restart(c.spec ++ [budget_microunits: 20])
        {:ok, budget} = Loom.budget(i, @context)
        refute budget.enabled
      end)

    assert log =~ "keeps its stored budget_microunits"
  end
end
