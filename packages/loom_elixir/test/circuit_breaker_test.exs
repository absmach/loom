# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomCircuitBreakerTest do
  # Circuit breakers on the virtual clock: failures open a breaker for every run,
  # waiting steps spend no attempts, one probe decides, and operators can force it.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # A dependency whose health the test switches: :ok, :down or :bad_input.
  defmodule Dependency do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner, mode: mode}) do
      health = :persistent_term.get(mode)
      send(owner, {:ran, envelope.workflow_id, health})

      case health do
        :ok ->
          Loom.Operation.result(envelope, :completed, %{"ok" => true})

        :down ->
          Loom.Operation.result(envelope, :failed, %{"reason" => "http_503"})

        :bad_input ->
          Loom.Operation.result(envelope, :failed, %{"reason" => "http_400"}, retryable: false)
      end
    end
  end

  # Journaled code calling the dependency through a breaker; a down dependency raises.
  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner, mode: mode} = options) do
      {:ok, answer} =
        Loom.Journal.step(
          options,
          "model",
          :read_only,
          :null,
          fn ->
            send(owner, {:called, envelope.workflow_id, envelope.attempt_id})
            if :persistent_term.get(mode) == :down, do: raise("provider down")
            {:ok, %{"answer" => 42}}
          end,
          circuit_breaker: "calls",
          wait_ms: 0
        )

      Loom.Operation.result(envelope, :completed, answer)
    end
  end

  defmodule Recorder do
    @behaviour Loom.Notifier
    def notify(package, %{owner: owner}) do
      send(owner, {:notified, package})
      :ok
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "circuit"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  setup do
    Loom.Clock.virtual()
    mode = {__MODULE__, System.unique_integer([:positive])}
    :persistent_term.put(mode, :down)

    on_exit(fn ->
      :loom_clock.virtual(false)
      :persistent_term.erase(mode)
    end)

    options = %{owner: self(), mode: mode}

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         rate_limits: %{"one" => %{limit: 1, period_ms: 3_600_000}},
         circuit_breakers: %{
           "dep" => %{failure_threshold: 2, open_ms: 10_000, max_open_ms: 40_000},
           "fast" => %{failure_threshold: 1, when_open: :fail},
           "calls" => %{failure_threshold: 1, open_ms: 30_000}
         },
         notification: %{
           types: [:circuit_opened],
           adapter: Recorder,
           adapter_options: %{owner: self()},
           poll_ms: 20
         },
         operations: %{
           {"fixture.dependency", "1"} => %{
             module: Dependency,
             options: options,
             effect: :read_only
           },
           {"agent.call", "1"} => %{
             module: Agent,
             options: options,
             effect: :read_only,
             journaled: true
           }
         }}
      )

    %{i: i, mode: mode}
  end

  defp definition(breaker, operation \\ "fixture.dependency", attempts \\ 1) do
    limits = %{
      max_steps: 2,
      max_attempts: attempts,
      max_duration_ms: 86_400_000,
      max_output_bytes: 4096,
      max_cost_microunits: 0
    }

    options = if breaker, do: [circuit_breaker: breaker], else: []

    Loom.Workflow.new("guarded", definition_version: "1", policy_version: "1", limits: limits)
    |> Loom.Workflow.operation("call", operation, "1", options)
  end

  defp submit(i, definition, id) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, %{}))

    run
  end

  defp step(i, run) do
    {:ok, snapshot} = Loom.get(i, @context, run)
    hd(snapshot.steps)
  end

  defp breaker(i, name) do
    {:ok, %{circuit_breakers: breakers}} = Loom.circuit_breakers(i, @context)
    Enum.find(breakers, &(&1.name == name))
  end

  defp await_step(i, run, status) do
    Enum.find_value(1..200, fn _ ->
      if step(i, run).status == status, do: true, else: Process.sleep(20) && nil
    end) || flunk("step of #{run} never reached #{status}: #{inspect(step(i, run))}")
  end

  test "failures open the breaker; steps wait, one probe reopens it longer, then closes it", c do
    d = definition("dep")

    for id <- ~w(a b) do
      run = submit(c.i, d, id)
      assert_receive {:ran, ^run, :down}, 2_000
      {:ok, _} = Loom.Testing.await_status(c.i, @context, run, :failed)
    end

    assert %{state: :open, opened_count: 1, recent_failures: 0} = breaker(c.i, "dep")

    assert_receive {:notified,
                    %{type: :circuit_opened, circuit_breaker: %{name: "dep", failures: 2}}},
                   3_000

    # A step submitted now waits at dispatch without running.
    waiting = submit(c.i, d, "c")
    refute_receive {:ran, _, _}, 300
    held = step(c.i, waiting)
    assert held.status == :ready
    assert held.circuit_open.circuit_breakers == ["dep"]

    # After open_ms it goes through as the probe; still down, so the breaker
    # opens again for twice as long.
    {:ok, _} = Loom.Clock.advance(10_000)
    assert_receive {:ran, ^waiting, :down}, 2_000
    {:ok, _} = Loom.Testing.await_status(c.i, @context, waiting, :failed)
    assert %{state: :open, opened_count: 2} = again = breaker(c.i, "dep")
    assert again.retry_at_unix_ms - again.opened_at_unix_ms == 20_000
    # Only the first opening notifies.
    refute_receive {:notified, %{type: :circuit_opened}}, 300

    later = submit(c.i, d, "d")
    {:ok, _} = Loom.Clock.advance(19_000)
    refute_receive {:ran, _, _}, 300

    :persistent_term.put(c.mode, :ok)
    {:ok, _} = Loom.Clock.advance(1_000)
    assert_receive {:ran, ^later, :ok}, 2_000
    {:ok, _} = Loom.Testing.await_status(c.i, @context, later, :completed)
    assert %{state: :closed, probes_in_flight: 0} = breaker(c.i, "dep")
    refute Map.has_key?(step(c.i, later), :circuit_open)

    # Closed again: steps run at once.
    next = submit(c.i, d, "e")
    assert_receive {:ran, ^next, :ok}, 2_000
  end

  defp outstanding(i, limit, id) do
    {:ok, current} = Loom.outstanding_capacity(i, @context)

    {:ok, _} =
      Loom.set_outstanding_capacity(i, @context, %{
        schema_version: 1,
        command_id: id,
        expected_revision: current.revision,
        max_outstanding: limit,
        reason: "test"
      })
  end

  # A half-open breaker's probe belongs to an attempt that runs. A step denied
  # admission after taking it (outstanding capacity here) runs nothing: the
  # probe is free again at once, not after probe_timeout_ms.
  test "a step denied admission does not keep the half-open breaker's probe", c do
    d = definition("dep")

    for id <- ~w(a b) do
      run = submit(c.i, d, id)
      assert_receive {:ran, ^run, :down}, 2_000
      {:ok, _} = Loom.Testing.await_status(c.i, @context, run, :failed)
    end

    {:ok, _} = Loom.Clock.advance(10_000)
    outstanding(c.i, 0, "closed")
    denied = submit(c.i, d, "denied")
    {:ok, _} = Loom.Testing.await_status(c.i, @context, denied, :failed)
    refute_received {:ran, ^denied, _}
    assert %{state: :half_open, probes_in_flight: 0} = breaker(c.i, "dep")

    outstanding(c.i, :null, "open")
    :persistent_term.put(c.mode, :ok)
    probe = submit(c.i, d, "probe")
    assert_receive {:ran, ^probe, :ok}, 2_000
    {:ok, _} = Loom.Testing.await_status(c.i, @context, probe, :completed)
    assert %{state: :closed} = breaker(c.i, "dep")
  end

  # Likewise a step that took the probe and then waits for a rate limit.
  test "a step waiting for a rate limit does not keep the half-open breaker's probe", c do
    d = definition("dep")

    for id <- ~w(a b) do
      run = submit(c.i, d, id)
      assert_receive {:ran, ^run, :down}, 2_000
      {:ok, _} = Loom.Testing.await_status(c.i, @context, run, :failed)
    end

    {:ok, _} = Loom.Clock.advance(10_000)
    :persistent_term.put(c.mode, :ok)
    limited = fn step -> %{d | steps: [Map.put(step, :rate_limits, [%{limiter: "one"}])]} end

    # The limiter's one unit goes to a step without the breaker.
    first = submit(c.i, limited.(Map.delete(hd(d.steps), :circuit_breaker)), "first")
    assert_receive {:ran, ^first, :ok}, 2_000

    waiting = submit(c.i, limited.(hd(d.steps)), "waiting")

    Enum.find_value(1..200, fn _ ->
      Map.has_key?(step(c.i, waiting), :rate_limited) || (Process.sleep(20) && nil)
    end) || flunk("never waited for the rate limit: #{inspect(step(c.i, waiting))}")

    assert step(c.i, waiting).rate_limited.limiters == ["one"]
    assert %{state: :half_open, probes_in_flight: 0} = breaker(c.i, "dep")

    probe = submit(c.i, d, "probe")
    assert_receive {:ran, ^probe, :ok}, 2_000
    {:ok, _} = Loom.Testing.await_status(c.i, @context, probe, :completed)
    assert %{state: :closed} = breaker(c.i, "dep")
  end

  test "non-retryable failures do not count; when_open: :fail fails at once", c do
    d = definition("fast")
    :persistent_term.put(c.mode, :bad_input)
    rejected = submit(c.i, d, "bad")
    {:ok, _} = Loom.Testing.await_status(c.i, @context, rejected, :failed)
    assert %{state: :closed} = breaker(c.i, "fast")

    :persistent_term.put(c.mode, :down)
    down = submit(c.i, d, "down")
    {:ok, _} = Loom.Testing.await_status(c.i, @context, down, :failed)
    assert %{state: :open} = breaker(c.i, "fast")

    fast = submit(c.i, d, "fast")
    {:ok, _} = Loom.Testing.await_status(c.i, @context, fast, :failed)
    refute_receive {:ran, ^fast, _}, 100
    assert step(c.i, fast).output == %{"reason" => "circuit_open"}
  end

  test "a guarded journaled call: a raise opens it, the step pauses, the probe call closes it",
       c do
    d = definition(nil, "agent.call", 3)
    run = submit(c.i, d, "agent")

    # The raise counts against "calls" and opens it; the replacement attempt finds
    # it open and pauses the step instead of calling again.
    assert_receive {:called, ^run, _}, 2_000
    await_step(c.i, run, :sleeping)
    refute_receive {:called, ^run, _}, 300
    assert %{state: :open} = breaker(c.i, "calls")

    {:ok, %{entries: entries}} = Loom.journal(c.i, @context, run, "call")
    assert Enum.any?(entries, &(&1.key == "model#circuit" and &1.status == :waiting))
    refute Enum.any?(entries, &(&1.key == "model" and &1.status == :completed))

    :persistent_term.put(c.mode, :ok)
    {:ok, _} = Loom.Clock.advance(30_000)
    assert_receive {:called, ^run, _}, 2_000
    {:ok, snapshot} = Loom.Testing.await_status(c.i, @context, run, :completed)
    assert hd(snapshot.steps).output == %{"answer" => 42}
    assert %{state: :closed} = breaker(c.i, "calls")
  end

  test "operators force a breaker open and back to auto, which probes first", c do
    :persistent_term.put(c.mode, :ok)

    command = %{
      command_id: "pause-dep",
      circuit_breaker: "dep",
      state: :open,
      reason: "provider incident"
    }

    assert {:ok, %{previous: :auto, current: :open} = receipt} =
             Loom.set_circuit_breaker(c.i, @context, command)

    assert {:ok, ^receipt} = Loom.set_circuit_breaker(c.i, @context, command)
    assert {:ok, ^receipt} = Loom.circuit_breaker_result(c.i, @context, "pause-dep")
    assert %{state: :open, override: :open, automatic_state: :closed} = breaker(c.i, "dep")

    held = submit(c.i, definition("dep"), "held")
    refute_receive {:ran, _, _}, 300

    assert {:ok, %{current: :auto}} =
             Loom.set_circuit_breaker(c.i, @context, %{
               command_id: "resume-dep",
               circuit_breaker: "dep",
               state: :auto,
               reason: "resolved"
             })

    assert_receive {:ran, ^held, :ok}, 2_000
    {:ok, _} = Loom.Testing.await_status(c.i, @context, held, :completed)
    assert %{state: :closed, override: :auto} = breaker(c.i, "dep")

    assert {:error, %{code: :circuit_breaker_not_configured}} =
             Loom.set_circuit_breaker(c.i, @context, %{
               command_id: "x",
               circuit_breaker: "none",
               state: :open,
               reason: "r"
             })
  end

  test "a step naming an unknown breaker is refused at submission", c do
    assert {:error, %{code: :invalid_input, reason: {:unknown_circuit_breaker, "missing"}}} =
             Loom.submit(
               c.i,
               @context,
               Loom.Workflow.submission(definition("missing"), "m", "m", %{})
             )
  end
end
