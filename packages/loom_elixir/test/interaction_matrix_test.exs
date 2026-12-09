# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomInteractionMatrixTest do
  # Pairs of features that touch the same run state, each driven through the
  # order an operator could plausibly use: pause with timers and resolved steps,
  # forks with gates, parents with waiting children, breakpoints and moved
  # timers across a restart.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Work do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      name = envelope.input["step"]["name"]
      send(owner, {:ran, envelope.workflow_id, name})
      Loom.Operation.result(envelope, :completed, %{"done" => name}, receipt_ref: "r")
    end
  end

  # A journaled agent turn: asks a person, then bumps a shared memory counter.
  defmodule Asker do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      send(owner, {:asking, envelope.workflow_id})

      answer =
        case Loom.Journal.ask(options, "q", %{"refund" => 10}, timeout_ms: 600_000) do
          {:ok, value} -> value
          :timeout -> "timeout"
        end

      {:ok, %{"value" => count}} =
        Loom.Journal.update_memory(options, "count", "agent", "count", &((&1 || 0) + 1))

      Loom.Operation.result(envelope, :completed, %{"answer" => answer, "count" => count},
        receipt_ref: "r"
      )
    end
  end

  # A journaled step that waits for a signal, then finishes.
  defmodule Waiter do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      {:ok, _} = Loom.Journal.wait(options, "w", "go", 600_000)
      Loom.Operation.result(envelope, :completed, %{}, receipt_ref: "r")
    end
  end

  # Claims a lock with a fixed value: a write a rewind repeats unchanged.
  defmodule Claimer do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      {:ok, %{"written" => written}} =
        Loom.Journal.put_memory(options, "claim", "agent", "lock", "held", expected_revision: 0)

      Loom.Operation.result(envelope, :completed, %{"claimed" => written}, receipt_ref: "r")
    end
  end

  # Holds its worker until the owner lets it go.
  defmodule Blocker do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:blocking, self()})

      receive do
        :go -> Loom.Operation.result(envelope, :completed, %{}, receipt_ref: "r")
      end
    end
  end

  # Runs only on remote workers.
  defmodule NeverHere do
    @behaviour Loom.Operation
    def execute(_, _), do: raise("a remote step ran in the instance")
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "matrix"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 8,
    max_attempts: 2,
    max_duration_ms: 7_200_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    spec = [
      id: Loom.PostgresTestStorage.id(),
      storage: Loom.PostgresTestStorage.storage(),
      authorization: %{module: Policy, options: %{}},
      operations: %{
        {"work", "1"} => %{module: Work, options: %{owner: self()}, effect: :read_only},
        {"block", "1"} => %{module: Blocker, options: %{owner: self()}, effect: :read_only},
        {"waiter", "1"} => %{
          module: Waiter,
          options: %{},
          effect: :idempotent_mutation,
          journaled: true
        },
        {"claim", "1"} => %{
          module: Claimer,
          options: %{},
          effect: :idempotent_mutation,
          journaled: true
        },
        {"ask", "1"} => %{
          module: Asker,
          options: %{owner: self()},
          effect: :idempotent_mutation,
          journaled: true
        },
        {"remote", "1"} => %{
          module: NeverHere,
          options: %{},
          effect: :idempotent_mutation,
          dispatch: :remote,
          lease_ms: 3000
        }
      }
    ]

    %{i: start(spec), spec: spec}
  end

  defp start(spec), do: start_supervised!(Supervisor.child_spec({Loom, spec}, id: :loom))

  defp new(name),
    do: Loom.Workflow.new(name, definition_version: "1", policy_version: "1", limits: @limits)

  defp work(d, id, deps),
    do: Loom.Workflow.operation(d, id, "work", "1", input: %{"name" => id}, dependencies: deps)

  defp submit(i, d, id, options \\ []) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, %{}, options))

    run
  end

  defp step(i, run, id) do
    {:ok, s} = Loom.get(i, @context, run)
    Enum.find(s.steps, &(&1.id == id))
  end

  defp eventually(fun) do
    Enum.find_value(1..400, fn _ -> fun.() || (Process.sleep(25) && nil) end) ||
      flunk("condition never held")
  end

  defp command(run, id, fields),
    do:
      Map.merge(%{schema_version: 1, command_id: id, workflow_id: run, reason: "matrix"}, fields)

  defp pause(i, run), do: {:ok, _} = Loom.pause(i, @context, command(run, "pause", %{}))
  defp unpause(i, run), do: {:ok, _} = Loom.unpause(i, @context, command(run, "unpause", %{}))

  defp status(i, run) do
    {:ok, s} = Loom.get(i, @context, run)
    s.status
  end

  defp decide(i, run, gate, id, decision) do
    {:ok, s} = Loom.get(i, @context, run)
    {:ok, command} = Loom.Workflow.decision(s, gate, id, decision, "r")
    Loom.decide_gate(i, @context, command)
  end

  test "a timer moved while paused fires, and the next step waits for the unpause", %{i: i} do
    d = new("nap") |> Loom.Workflow.sleep("nap", 3_600_000) |> work("b", ["nap"])
    run = submit(i, d, "nap")
    eventually(fn -> step(i, run, "nap").status == :sleeping end)
    pause(i, run)

    {:ok, _} =
      Loom.reschedule_timer(i, @context, command(run, "wake", %{step_id: "nap", delay_ms: 0}))

    eventually(fn -> step(i, run, "nap").status == :completed end)
    Process.sleep(300)
    assert status(i, run) == :paused
    refute_received {:ran, ^run, "b"}

    unpause(i, run)
    assert_receive {:ran, ^run, "b"}, 5_000
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
  end

  test "a wait resolved while paused releases its dependents only on unpause", %{i: i} do
    d = new("hold") |> Loom.Workflow.wait("w", "go", 600_000) |> work("b", ["w"])
    run = submit(i, d, "hold")
    eventually(fn -> step(i, run, "w").status == :waiting_signal end)
    pause(i, run)

    {:ok, _} =
      Loom.resolve_step(
        i,
        @context,
        command(run, "resolve", %{step_id: "w", outcome: :completed, output: %{"by" => "phone"}})
      )

    eventually(fn -> step(i, run, "w").status == :completed end)
    Process.sleep(300)
    refute_received {:ran, ^run, "b"}
    assert status(i, run) == :paused

    unpause(i, run)
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert Enum.find(done.steps, &(&1.id == "w")).output == %{"by" => "phone"}

    # The attempt admitted while paused is the one that ran on unpause: none is
    # left queued for good.
    assert [%{status: :completed}] = Enum.find(done.steps, &(&1.id == "b")).attempts
  end

  # A signal resumes a journaled step and a pause lands as its attempt is
  # admitted: the attempt kept for the unpause is the one that runs, and none
  # is left queued (it would keep the run from ever being cancelled).
  test "a step resumed by a signal as the run pauses runs on one attempt", %{i: i} do
    d = new("race") |> Loom.Workflow.operation("agent", "waiter", "1", input: %{})

    for n <- 1..25 do
      run = submit(i, d, "race-#{n}")
      eventually(fn -> step(i, run, "agent").status == :waiting_signal end)
      {:ok, s} = Loom.get(i, @context, run)

      {:ok, _} =
        Loom.signal(i, @context, %{
          schema_version: 1,
          command_id: "go",
          workflow_id: run,
          expected_revision: s.revision,
          step_id: "agent",
          signal_name: "go",
          value: n
        })

      _ = Loom.pause(i, @context, command(run, "pause", %{}))
      Process.sleep(Enum.random(0..30))
      _ = Loom.unpause(i, @context, command(run, "unpause", %{}))
      {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
      statuses = Enum.map(hd(done.steps).attempts, & &1.status)
      refute :queued in statuses, "run #{n}: attempts #{inspect(statuses)}"
    end
  end

  test "a fork and its original decide their gates independently", %{i: i} do
    d = new("review") |> work("a", []) |> Loom.Workflow.gate("g", "review", dependencies: ["a"])
    d = work(d, "c", ["g"])
    original = submit(i, d, "review")
    {:ok, _} = Loom.Testing.await_status(i, @context, original, :waiting_for_approval)

    {:ok, %{workflow_id: fork}} =
      Loom.fork(i, @context, %{
        schema_version: 1,
        command_id: "fork",
        workflow_id: original,
        step_id: "g"
      })

    {:ok, _} = Loom.Testing.await_status(i, @context, fork, :waiting_for_approval)
    refute_received {:ran, ^fork, "a"}

    assert {:ok, _} = decide(i, original, "g", "yes", :approve)
    {:ok, _} = Loom.Testing.await_status(i, @context, original, :completed, timeout: 10_000)
    Process.sleep(200)
    assert status(i, fork) == :waiting_for_approval

    assert {:ok, _} = decide(i, fork, "g", "no", :reject)
    {:ok, _} = Loom.Testing.await_status(i, @context, fork, :rejected, timeout: 10_000)
    assert status(i, original) == :completed
    refute_received {:ran, ^fork, "c"}
  end

  test "cancelling a parent ends the child that waits for a signal", %{i: i} do
    child = new("waiting-child") |> Loom.Workflow.wait("w", "go", 600_000)
    d = new("parent") |> Loom.Workflow.child("kid", child, %{})
    parent = submit(i, d, "parent")

    kid =
      eventually(fn ->
        {:ok, %{workflows: list}} = Loom.list(i, @context, search: "waiting-child")

        case list do
          [%{workflow_id: id}] -> step(i, id, "w").status == :waiting_signal && id
          _ -> nil
        end
      end)

    {:ok, s} = Loom.get(i, @context, parent)
    {:ok, _} = Loom.cancel(i, @context, Loom.Workflow.cancellation(s, "stop", "matrix"))
    {:ok, _} = Loom.Testing.await_status(i, @context, parent, :cancelled, timeout: 10_000)
    {:ok, _} = Loom.Testing.await_status(i, @context, kid, :cancelled, timeout: 10_000)
  end

  @tag :postgres
  test "a breakpoint set before a restart still stops the run after it", c do
    d = new("bp") |> Loom.Workflow.sleep("nap", 700) |> work("b", ["nap"])
    run = submit(c.i, d, "bp", breakpoints: [%{step_id: "b"}])
    eventually(fn -> step(c.i, run, "nap").status == :sleeping end)

    :ok = stop_supervised(:loom)
    i = start(c.spec)

    eventually(fn -> status(i, run) == :paused end)
    {:ok, s} = Loom.get(i, @context, run)
    assert %{breakpoint: %{step_id: "b"}} = s.pause
    refute_received {:ran, ^run, "b"}

    eventually(fn -> match?({:ok, _}, Loom.unpause(i, @context, command(run, "go", %{}))) end)
    assert_receive {:ran, ^run, "b"}, 5_000
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
  end

  @tag :postgres
  test "a timer moved before a restart keeps its new time", c do
    d = new("moved") |> Loom.Workflow.sleep("nap", 3_600_000) |> work("b", ["nap"])
    run = submit(c.i, d, "moved")
    eventually(fn -> step(c.i, run, "nap").status == :sleeping end)

    {:ok, _} =
      Loom.reschedule_timer(
        c.i,
        @context,
        command(run, "soon", %{step_id: "nap", delay_ms: 800})
      )

    :ok = stop_supervised(:loom)
    i = start(c.spec)

    assert_receive {:ran, ^run, "b"}, 10_000
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
  end

  defp asker(i, name) do
    d = new(name) |> Loom.Workflow.operation("agent", "ask", "1", input: %{})
    run = submit(i, d, name)
    eventually(fn -> question(i, run) end)
    run
  end

  defp question(i, run) do
    {:ok, s} = Loom.get(i, @context, run)
    s.questions != [] && hd(s.questions)
  end

  defp answer(i, run, id, value),
    do:
      Loom.answer(i, @context, %{
        command_id: id,
        workflow_id: run,
        step_id: "agent",
        answer: value
      })

  defp output(i, run) do
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    hd(done.steps).output
  end

  defp count(i) do
    {:ok, %{value: value}} = Loom.get_memory(i, @context, "agent", "count")
    if value == :null, do: nil, else: value
  end

  test "a question answered while paused resumes the step only on unpause", %{i: i} do
    run = asker(i, "paused-ask")
    pause(i, run)
    assert {:ok, _} = answer(i, run, "yes", %{"ok" => true})
    Process.sleep(300)
    assert status(i, run) == :paused
    assert count(i) == nil

    unpause(i, run)
    assert output(i, run) == %{"answer" => %{"ok" => true}, "count" => 1}
  end

  test "cancelling a run closes its open question", %{i: i} do
    run = asker(i, "cancel-ask")
    {:ok, s} = Loom.get(i, @context, run)
    {:ok, _} = Loom.cancel(i, @context, Loom.Workflow.cancellation(s, "stop", "matrix"))
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :cancelled, timeout: 10_000)
    assert done.questions == []
    assert {:error, %{code: :workflow_not_active}} = answer(i, run, "late", %{"ok" => 1})
  end

  # Memory is read afresh in a rewound run (it may have changed since), so a
  # read-modify-write counts again; the recorded answer is reused, and a fresh
  # journal asks again.
  test "a rewind reuses the recorded answer and reads memory afresh", %{i: i} do
    run = asker(i, "rewind-ask")
    {:ok, _} = answer(i, run, "yes", %{"ok" => "first"})
    assert output(i, run) == %{"answer" => %{"ok" => "first"}, "count" => 1}

    reused = rewind(i, run, "agent", "again", :reuse)
    assert output(i, reused) == %{"answer" => %{"ok" => "first"}, "count" => 2}

    fresh = rewind(i, run, "agent", "anew", :fresh)
    eventually(fn -> question(i, fresh) end)
    {:ok, _} = answer(i, fresh, "yes-2", %{"ok" => "second"})
    assert output(i, fresh) == %{"answer" => %{"ok" => "second"}, "count" => 3}
  end

  # A write the rewound run repeats unchanged is reused, not applied again: the
  # claim it made stays its own instead of colliding with itself.
  test "a rewind reusing the journal reuses an unchanged memory write", %{i: i} do
    d = new("claim") |> Loom.Workflow.operation("agent", "claim", "1", input: %{})
    run = submit(i, d, "claim")
    assert output(i, run) == %{"claimed" => true}

    assert output(i, rewind(i, run, "agent", "again", :reuse)) == %{"claimed" => true}
    assert output(i, rewind(i, run, "agent", "anew", :fresh)) == %{"claimed" => false}
  end

  defp rewind(i, run, step, id, journal) do
    {:ok, %{workflow_id: new}} =
      Loom.rewind(i, @context, %{
        schema_version: 1,
        command_id: id,
        workflow_id: run,
        step_id: step,
        journal: journal
      })

    new
  end

  @tag :postgres
  test "a question open across a restart is answered after it", c do
    run = asker(c.i, "restart-ask")
    :ok = stop_supervised(:loom)
    i = start(c.spec)

    eventually(fn -> question(i, run) end)
    eventually(fn -> match?({:ok, _}, answer(i, run, "after", %{"ok" => "late"})) end)
    assert output(i, run) == %{"answer" => %{"ok" => "late"}, "count" => 1}
  end

  # Remote workers against pause, cancel and parents.

  defp remote(d, id, deps),
    do: Loom.Workflow.operation(d, id, "remote", "1", input: %{}, dependencies: deps)

  defp offered(i, run) do
    eventually(fn ->
      case Loom.Workers.pending(i, @context, %{workflow_id: run}) do
        {:ok, %{attempts: [%{attempt_id: a}]}} -> a
        _ -> nil
      end
    end)
  end

  defp claim(run, attempt, claim), do: %{workflow_id: run, attempt_id: attempt, claim_id: claim}

  # What a worker polling the whole scope is offered.
  defp discovered(i) do
    {:ok, %{attempts: attempts}} =
      Loom.Workers.discover(i, @context, %{operations: [%{operation: "remote", version: "1"}]})

    Enum.map(attempts, & &1.attempt_id)
  end

  defp finish(i, command) do
    Loom.Workers.complete(
      i,
      @context,
      Map.merge(command, %{outcome: :completed, output: %{"ok" => true}, receipt_ref: "w"})
    )
  end

  test "a remote step a worker finishes while paused releases its dependents only on unpause",
       %{i: i} do
    run = submit(i, new("remote-pause") |> remote("r", []) |> work("b", ["r"]), "remote-pause")
    worker = claim(run, offered(i, run), "w")
    assert {:ok, _} = Loom.Workers.claim(i, @context, worker)
    assert {:ok, _} = Loom.Workers.start(i, @context, worker)
    pause(i, run)

    # The worker was already running: its report is still taken.
    assert {:ok, _} = finish(i, worker)
    eventually(fn -> step(i, run, "r").status == :completed end)
    Process.sleep(300)
    assert status(i, run) == :paused
    refute_received {:ran, ^run, "b"}

    unpause(i, run)
    assert_receive {:ran, ^run, "b"}, 5_000
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
  end

  test "a paused run offers no remote attempt, and offers it again on unpause", %{i: i} do
    run = submit(i, new("remote-offer") |> remote("r", []), "remote-offer")
    attempt = offered(i, run)
    assert attempt in discovered(i)
    pause(i, run)

    # Neither its own pending list nor discovery over the scope lists it, and
    # it cannot be claimed.
    assert {:ok, %{attempts: []}} = Loom.Workers.pending(i, @context, %{workflow_id: run})
    refute attempt in discovered(i)
    worker = claim(run, attempt, "w")
    assert {:error, %{code: :run_paused}} = Loom.Workers.claim(i, @context, worker)

    unpause(i, run)
    assert offered(i, run) == attempt
    assert attempt in discovered(i)
    assert {:ok, _} = Loom.Workers.claim(i, @context, worker)
    assert {:ok, _} = Loom.Workers.start(i, @context, worker)
    assert {:ok, _} = finish(i, worker)
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert [%{attempt_id: ^attempt, status: :completed}] = hd(done.steps).attempts
  end

  test "a waiting worker is woken when a paused run is unpaused", %{i: i} do
    run = submit(i, new("remote-wake") |> remote("r", []), "remote-wake")
    attempt = offered(i, run)
    pause(i, run)
    owner = self()

    spawn_link(fn ->
      {:ok, %{attempts: found}} =
        Loom.Workers.discover(i, @context, %{
          operations: [%{operation: "remote", version: "1"}],
          wait_ms: 10_000
        })

      send(owner, {:found, Enum.map(found, & &1.attempt_id), System.monotonic_time(:millisecond)})
    end)

    Process.sleep(300)
    refute_received {:found, _, _}
    unpaused_at = System.monotonic_time(:millisecond)
    unpause(i, run)
    assert_receive {:found, [^attempt], at}, 5_000
    assert at - unpaused_at < 900
  end

  test "a breakpoint elsewhere in the run parks its queued remote attempt", %{i: i} do
    # `a` waits until the remote attempt is on offer, so the breakpoint before
    # `b` pauses a run whose attempt is queued for workers.
    d =
      new("remote-bp")
      |> remote("r", [])
      |> Loom.Workflow.wait("a", "go", 600_000)
      |> work("b", ["a"])

    run = submit(i, d, "remote-bp", breakpoints: [%{step_id: "b"}])
    attempt = offered(i, run)
    assert attempt in discovered(i)
    eventually(fn -> step(i, run, "a").status == :waiting_signal end)

    {:ok, _} =
      Loom.resolve_step(i, @context, command(run, "go", %{step_id: "a", outcome: :completed}))

    eventually(fn -> status(i, run) == :paused end)
    refute attempt in discovered(i)
    assert {:ok, %{attempts: []}} = Loom.Workers.pending(i, @context, %{workflow_id: run})

    unpause(i, run)
    assert offered(i, run) == attempt
    worker = claim(run, attempt, "w")
    assert {:ok, _} = Loom.Workers.claim(i, @context, worker)
    assert {:ok, _} = Loom.Workers.start(i, @context, worker)
    assert {:ok, _} = finish(i, worker)
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
  end

  test "a remote step is not started while its run is paused", %{i: i} do
    run = submit(i, new("remote-held") |> remote("r", []), "remote-held")
    attempt = offered(i, run)
    worker = claim(run, attempt, "w")
    assert {:ok, _} = Loom.Workers.claim(i, @context, worker)
    pause(i, run)

    # Claimed before the pause, but not yet permitted to execute.
    assert {:error, %{code: :run_paused}} = Loom.Workers.start(i, @context, worker)
    assert {:ok, %{attempts: []}} = Loom.Workers.pending(i, @context, %{workflow_id: run})
    Process.sleep(200)
    assert status(i, run) == :paused

    # Its lease lapses while paused: parked, not offered.
    Process.sleep(3_500)
    refute attempt in discovered(i)
    assert {:ok, %{attempts: []}} = Loom.Workers.pending(i, @context, %{workflow_id: run})

    unpause(i, run)
    assert offered(i, run) == attempt
    worker = claim(run, attempt, "again")
    assert {:ok, _} = Loom.Workers.claim(i, @context, worker)
    assert {:ok, _} = Loom.Workers.start(i, @context, worker)
    assert {:ok, _} = finish(i, worker)
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
  end

  test "cancelling a run ends a claimed remote attempt no worker started", %{i: i} do
    run = submit(i, new("remote-cancel") |> remote("r", []), "remote-cancel")
    worker = claim(run, offered(i, run), "w")
    assert {:ok, _} = Loom.Workers.claim(i, @context, worker)

    {:ok, s} = Loom.get(i, @context, run)
    {:ok, _} = Loom.cancel(i, @context, Loom.Workflow.cancellation(s, "stop", "matrix"))
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :cancelled, timeout: 10_000)

    assert [%{status: :cancelled}] = hd(done.steps).attempts
    assert {:error, _} = Loom.Workers.start(i, @context, worker)
    assert {:ok, %{attempts: []}} = Loom.Workers.pending(i, @context, %{workflow_id: run})
  end

  test "cancelling a parent ends its child's remote attempt", %{i: i} do
    child = new("remote-child") |> remote("r", [])
    parent = submit(i, new("parent") |> Loom.Workflow.child("kid", child, %{}), "remote-parent")

    kid =
      eventually(fn ->
        {:ok, %{workflows: list}} = Loom.list(i, @context, search: "remote-child")

        case list do
          [%{workflow_id: id}] -> id
          _ -> nil
        end
      end)

    worker = claim(kid, offered(i, kid), "w")
    assert {:ok, _} = Loom.Workers.claim(i, @context, worker)
    {:ok, s} = Loom.get(i, @context, parent)
    {:ok, _} = Loom.cancel(i, @context, Loom.Workflow.cancellation(s, "stop", "matrix"))
    {:ok, _} = Loom.Testing.await_status(i, @context, parent, :cancelled, timeout: 10_000)
    {:ok, _} = Loom.Testing.await_status(i, @context, kid, :cancelled, timeout: 10_000)
    assert {:error, _} = Loom.Workers.start(i, @context, worker)
  end

  test "a claim that lapses while paused is offered again after the unpause", %{i: i} do
    run = submit(i, new("remote-lapse") |> remote("r", []), "remote-lapse")
    attempt = offered(i, run)
    gone = claim(run, attempt, "gone")
    assert {:ok, _} = Loom.Workers.claim(i, @context, gone)
    pause(i, run)
    Process.sleep(3_500)
    unpause(i, run)

    # The same attempt, to a new worker; the lapsed claim is good for nothing.
    assert offered(i, run) == attempt
    assert {:error, _} = Loom.Workers.start(i, @context, gone)
    next = claim(run, attempt, "next")
    assert {:ok, _} = Loom.Workers.claim(i, @context, next)
    assert {:ok, _} = Loom.Workers.start(i, @context, next)
    assert {:ok, _} = finish(i, next)
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert [%{attempt_id: ^attempt, status: :completed}] = hd(done.steps).attempts
  end

  test "a remote retry falling due while paused is offered only after the unpause", %{i: i} do
    d =
      new("remote-retry")
      |> Loom.Workflow.operation("r", "remote", "1",
        input: %{},
        retry: %{max_attempts: 2, initial_delay_ms: 50}
      )

    run = submit(i, d, "remote-retry")
    first = offered(i, run)
    worker = claim(run, first, "w1")
    assert {:ok, _} = Loom.Workers.claim(i, @context, worker)
    assert {:ok, _} = Loom.Workers.start(i, @context, worker)
    pause(i, run)

    assert {:ok, _} =
             Loom.Workers.complete(
               i,
               @context,
               Map.merge(worker, %{
                 outcome: :failed,
                 output: %{"reason" => "flaky"},
                 receipt_ref: "w",
                 retryable: true
               })
             )

    # The retry is due long before this, but a paused run starts nothing.
    Process.sleep(500)
    assert status(i, run) == :paused
    assert {:ok, %{attempts: []}} = Loom.Workers.pending(i, @context, %{workflow_id: run})
    refute Enum.any?(discovered(i), &(&1 != first and &1 in attempt_ids(i, run)))

    unpause(i, run)
    second = offered(i, run)
    assert second != first
    worker = claim(run, second, "w2")
    assert {:ok, _} = Loom.Workers.claim(i, @context, worker)
    assert {:ok, _} = Loom.Workers.start(i, @context, worker)
    assert {:ok, _} = finish(i, worker)
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)

    assert [:failed, :completed] =
             hd(done.steps).attempts |> Enum.sort_by(& &1.number) |> Enum.map(& &1.status)
  end

  test "a fork after an operator resolved a lost remote step reuses the stated output", %{i: i} do
    run = submit(i, new("remote-fork") |> remote("r", []) |> work("b", ["r"]), "remote-fork")
    lost = claim(run, offered(i, run), "lost")
    assert {:ok, _} = Loom.Workers.claim(i, @context, lost)
    assert {:ok, _} = Loom.Workers.start(i, @context, lost)
    {:ok, s} = Loom.Testing.await_status(i, @context, run, :suspended, timeout: 10_000)

    {:ok, _} =
      Loom.resolve_step(
        i,
        @context,
        command(run, "stated", %{step_id: "r", outcome: :completed, output: %{"by" => "hand"}})
      )

    {:ok, s} = Loom.get(i, @context, s.workflow_id)
    {:ok, _} = Loom.resume(i, @context, Loom.Workflow.resumption(s, "go-on"))
    assert_receive {:ran, ^run, "b"}, 5_000
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)

    {:ok, %{workflow_id: fork}} =
      Loom.fork(i, @context, %{
        schema_version: 1,
        command_id: "fork",
        workflow_id: run,
        step_id: "b"
      })

    assert_receive {:ran, ^fork, "b"}, 5_000
    {:ok, done} = Loom.Testing.await_status(i, @context, fork, :completed, timeout: 10_000)
    assert step(i, fork, "r").output == %{"by" => "hand"}
    assert {:ok, %{attempts: []}} = Loom.Workers.pending(i, @context, %{workflow_id: fork})
    assert done.status == :completed
  end

  # A worker slot freed while the run is paused leaves its admitted attempt
  # queued for the unpause, known only to the store. A cancel must end it too:
  # a queued attempt holds an outstanding-operation slot.
  test "a cancel of a paused run ends the attempt it admitted before the pause", %{i: i} do
    {:ok, workers} = Loom.capacity(i, @context)

    {:ok, _} =
      Loom.set_capacity(i, @context, %{
        schema_version: 1,
        command_id: "one-worker",
        expected_revision: workers.revision,
        max_workers: 1,
        reason: "matrix"
      })

    blocker = submit(i, Loom.Workflow.operation(new("hog"), "x", "block", "1"), "hog")
    assert_receive {:blocking, worker}, 5_000

    run = submit(i, work(new("late"), "b", []), "late")
    eventually(fn -> match?([%{status: :queued}], step(i, run, "b").attempts) end)
    pause(i, run)
    send(worker, :go)
    {:ok, _} = Loom.Testing.await_status(i, @context, blocker, :completed, timeout: 10_000)
    Process.sleep(200)
    assert [%{status: :queued}] = step(i, run, "b").attempts

    {:ok, s} = Loom.get(i, @context, run)

    {:ok, _} =
      Loom.cancel(i, @context, command(run, "stop", %{expected_revision: s.revision}))

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :cancelled, timeout: 10_000)
    assert [%{status: :cancelled} = a] = Enum.find(done.steps, &(&1.id == "b")).attempts
    refute a.capacity.status == :held
    refute_received {:ran, ^run, "b"}
  end

  defp attempt_ids(i, run) do
    {:ok, s} = Loom.get(i, @context, run)
    for st <- s.steps, a <- st.attempts, do: a.attempt_id
  end
end
