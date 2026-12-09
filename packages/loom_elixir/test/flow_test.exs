# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomFlowTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, %{actor: %{authority_ref: "grant"}}, _, _), do: :allow
    def authorize(_, _, _, _), do: :deny
  end

  defmodule Echo do
    @behaviour Loom.Operation
    def execute(envelope, _),
      do: Loom.Operation.result(envelope, :completed, envelope.input["workflow"])
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "flow"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{{"fixture.echo", "1"} => %{module: Echo, options: %{}, effect: :read_only}}}
      )

    %{i: i}
  end

  @limits %{
    max_steps: 4,
    max_attempts: 1,
    max_duration_ms: 60_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  # One wait step keeps a run active until it is signalled "go".
  defp waiting(name, flow) do
    Loom.Workflow.new(name,
      definition_version: "1",
      policy_version: "1",
      limits: @limits,
      flow: flow
    )
    |> Loom.Workflow.wait("hold", "go", 60_000)
  end

  # One operation step: the run completes as soon as it starts.
  defp instant(name, flow) do
    Loom.Workflow.new(name,
      definition_version: "1",
      policy_version: "1",
      limits: @limits,
      flow: flow
    )
    |> Loom.Workflow.operation("echo", "fixture.echo", "1")
  end

  defp submit(i, definition, id, input, options \\ []) do
    Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, input, options))
  end

  defp run!(i, definition, id, input, options \\ []) do
    {:ok, %{workflow_id: run}} = submit(i, definition, id, input, options)
    run
  end

  defp shed_retry(fun, tries \\ 50) do
    fun.()
  rescue
    e in MatchError ->
      case e.term do
        {:error, %{code: :unavailable}} when tries > 0 ->
          Process.sleep(20 + :rand.uniform(80))
          shed_retry(fun, tries - 1)

        _ ->
          reraise e, __STACKTRACE__
      end
  end

  defp status(i, run) do
    {:ok, %{status: status}} = Loom.get(i, @context, run)
    status
  end

  defp await(i, run, status),
    do: Loom.Testing.await_status(i, @context, run, status, timeout: 8_000)

  defp await_waiting(i, run, tries \\ 400) do
    {:ok, s} = Loom.get(i, @context, run)

    cond do
      hd(s.steps).status == :waiting_signal -> s
      tries == 0 -> flunk("#{run} never waited (#{s.status})")
      true -> Process.sleep(10) && await_waiting(i, run, tries - 1)
    end
  end

  defp go(i, run) do
    s = await_waiting(i, run)

    signalled =
      Loom.signal(i, @context, %{
        schema_version: 1,
        command_id: "go-#{run}",
        workflow_id: run,
        expected_revision: s.revision,
        step_id: "hold",
        signal_name: "go",
        value: %{}
      })

    unless match?({:ok, _}, signalled), do: flunk_run(i, run, "signal: #{inspect(signalled)}", s)

    case await(i, run, :completed) do
      {:ok, _} -> :ok
      other -> flunk_run(i, run, "never completed: #{inspect(other)}", s)
    end
  end

  # Fails with what the run did, for a failure that only shows now and then.
  defp flunk_run(i, run, message, seen) do
    {:ok, now} = Loom.get(i, @context, run)
    {:ok, %{events: events}} = Loom.events(i, @context, run, limit: 100)

    flunk(
      "#{run} #{message}\n  seen at revision #{seen.revision}: #{seen.status} " <>
        "#{inspect(Enum.map(seen.steps, &{&1.id, &1.status}))}\n" <>
        "  now revision #{now.revision}: #{now.status} " <>
        "#{inspect(Enum.map(now.steps, &{&1.id, &1.status}))}\n" <>
        "  events: #{Enum.map_join(events, ", ", &"#{&1.sequence}:#{&1.type}")}"
    )
  end

  test "max_running queues runs per key and releases them in priority then arrival order",
       %{i: i} do
    d = waiting("per-user", Loom.Workflow.flow(["user"], max_running: 1))

    first = run!(i, d, "a1", %{"user" => "ann"})
    await_waiting(i, first)
    second = run!(i, d, "a2", %{"user" => "ann"})
    third = run!(i, d, "a3", %{"user" => "ann"})
    urgent = run!(i, d, "a4", %{"user" => "ann"}, priority: :high)
    other = run!(i, d, "b1", %{"user" => "bob"})

    assert status(i, second) == :held and status(i, third) == :held and status(i, urgent) == :held
    await_waiting(i, other)

    # Retrying a held submission returns the same run.
    assert {:ok, %{workflow_id: ^second}} = submit(i, d, "a2", %{"user" => "ann"})

    go(i, first)
    await_waiting(i, urgent)
    assert status(i, second) == :held and status(i, third) == :held

    go(i, urgent)
    await_waiting(i, second)
    assert status(i, third) == :held
    go(i, second)
    go(i, third)
    go(i, other)

    {:ok, events} = Loom.events(i, @context, third)

    assert Enum.map(events.events, & &1.type) |> Enum.take(3) ==
             ["workflow_submitted", "workflow_released", "workflow_started"]
  end

  test "concurrent submissions never exceed max_running", %{i: i} do
    d = waiting("burst", Loom.Workflow.flow(["k"], max_running: 2))

    # A burst can be shed (`unavailable`) by a busy store; clients retry it.
    runs =
      1..20
      |> Task.async_stream(
        fn n -> shed_retry(fn -> run!(i, d, "burst-#{n}", %{"k" => "same"}) end) end,
        max_concurrency: 20
      )
      |> Enum.map(fn {:ok, run} -> run end)

    statuses = Enum.map(runs, &status(i, &1))
    assert Enum.count(statuses, &(&1 == :held)) == 18
    assert Enum.count(statuses, &(&1 == :running)) == 2
  end

  test "submit_many handles each item in order, independently and idempotently", %{i: i} do
    d = waiting("bulk", Loom.Workflow.flow([], max_running: 1))
    bad = waiting("bulk-bad", %{key: []})

    items = [
      Loom.Workflow.submission(d, "m1", "m1", %{}),
      Loom.Workflow.submission(bad, "m2", "m2", %{}),
      Loom.Workflow.submission(d, "m3", "m3", %{}, priority: :low),
      Loom.Workflow.submission(d, "m4", "m4", %{})
    ]

    assert {:ok, %{runs: runs}} = Loom.submit_many(i, @context, items)
    assert Enum.map(runs, & &1.command_id) == ["m1", "m2", "m3", "m4"]

    assert [
             %{status: :accepted, workflow_id: first},
             %{status: :rejected, error: %{reason: :flow_limit_required}},
             %{status: :accepted, workflow_id: low},
             %{status: :accepted, workflow_id: normal}
           ] = runs

    assert {:ok, %{runs: again}} = Loom.submit_many(i, @context, items)

    assert Enum.map(again, &Map.get(&1, :workflow_id)) ==
             Enum.map(runs, &Map.get(&1, :workflow_id))

    await_waiting(i, first)
    assert status(i, low) == :held and status(i, normal) == :held
    go(i, first)
    # The normal-priority run goes before the earlier low-priority one.
    await_waiting(i, normal)
    go(i, normal)
    go(i, low)

    assert {:error, %{code: :invalid_request}} = Loom.submit_many(i, @context, [])
  end

  test "cancel_newest rejects a run over the limit; runs without the key share a group",
       %{i: i} do
    d =
      waiting("single", Loom.Workflow.flow(["tenant"], max_running: 1, strategy: :cancel_newest))

    first = run!(i, d, "s1", %{})
    await_waiting(i, first)
    assert {:error, %{code: :flow_limit_reached}} = submit(i, d, "s2", %{"other" => 1})
    go(i, first)
    second = run!(i, d, "s3", %{})
    await_waiting(i, second)
    go(i, second)
  end

  test "cancel_in_progress cancels the running run so the newest runs next", %{i: i} do
    d =
      waiting(
        "latest",
        Loom.Workflow.flow(["doc"], max_running: 1, strategy: :cancel_in_progress)
      )

    old = run!(i, d, "l1", %{"doc" => 7})
    await_waiting(i, old)
    new = run!(i, d, "l2", %{"doc" => 7})
    {:ok, _} = await(i, old, :cancelled)
    await_waiting(i, new)
    go(i, new)
  end

  test "rate limits starts per key in a window", %{i: i} do
    d = instant("throttled", Loom.Workflow.flow(["k"], rate: %{limit: 2, period_ms: 1_000}))
    started = System.monotonic_time(:millisecond)
    runs = for n <- 1..3, do: run!(i, d, "r#{n}", %{"k" => "x"})
    [a, b, c] = runs
    # The third start waits for the window to pass; a slow machine may already
    # be past it, never before it.
    third = status(i, c)
    assert third == :held or System.monotonic_time(:millisecond) - started >= 1_000
    {:ok, _} = await(i, a, :completed)
    {:ok, _} = await(i, b, :completed)
    {:ok, _} = await(i, c, :completed)
    assert System.monotonic_time(:millisecond) - started >= 900
  end

  test "debounce runs only the last of a burst, with its input", %{i: i} do
    d = instant("debounced", Loom.Workflow.flow(["k"], debounce: %{wait_ms: 300}))
    runs = for n <- 1..3, do: run!(i, d, "d#{n}", %{"k" => "x", "n" => n})
    last_at = System.monotonic_time(:millisecond)
    [a, b, c] = runs
    assert status(i, a) == :cancelled and status(i, b) == :cancelled
    assert status(i, c) == :held

    # Released when the wait ends, not on the next once-a-second tick. Measured
    # to the release itself: running the step adds storage time on PostgreSQL.
    released =
      Enum.find_value(1..200, fn _ ->
        (status(i, c) != :held && System.monotonic_time(:millisecond)) ||
          (Process.sleep(10) && nil)
      end)

    assert released - last_at < 700
    {:ok, done} = await(i, c, :completed)
    assert hd(done.steps).output["n"] == 3

    # max_wait_ms caps how long a steady stream can postpone a run: submissions every
    # 100 ms for 1.5 s would postpone an uncapped run past 1.9 s; the cap starts one
    # by about 0.5 s after the first submission.
    capped =
      instant("capped", Loom.Workflow.flow(["k"], debounce: %{wait_ms: 400, max_wait_ms: 500}))

    # Stop at the first completed run; record when it was seen.
    {runs, seen} =
      Enum.reduce_while(1..15, {[], nil}, fn n, {runs, _} ->
        runs = [run!(i, capped, "c#{n}", %{"k" => "x"}) | runs]
        Process.sleep(100)

        if Enum.any?(runs, &(status(i, &1) == :completed)),
          do: {:halt, {runs, n}},
          else: {:cont, {runs, nil}}
      end)

    assert seen, "no run completed while the stream continued (#{length(runs)} submitted)"
    assert seen < 15
  end

  test "runs released from a definition pause still honour the flow limit", %{i: i} do
    d = waiting("paused-flow", Loom.Workflow.flow([], max_running: 1))

    pause = fn command_id, paused ->
      {:ok, current} = Loom.definition_pause(i, @context, "paused-flow")

      {:ok, _} =
        Loom.set_definition_pause(i, @context, %{
          command_id: command_id,
          name: "paused-flow",
          expected_revision: current.revision,
          paused: paused,
          reason: "test"
        })
    end

    pause.("pause", true)
    a = run!(i, d, "pf1", %{})
    b = run!(i, d, "pf2", %{})
    assert status(i, a) == :held and status(i, b) == :held
    pause.("resume", false)
    await_waiting(i, a)
    Process.sleep(1_200)
    assert status(i, b) == :held
    go(i, a)
    await_waiting(i, b)
    go(i, b)
  end

  test "held runs can be cancelled and the next one starts", %{i: i} do
    d = waiting("cancel-held", Loom.Workflow.flow(["u"], max_running: 1))
    first = run!(i, d, "h1", %{"u" => 1})
    await_waiting(i, first)
    held = run!(i, d, "h2", %{"u" => 1})
    next = run!(i, d, "h3", %{"u" => 1})
    {:ok, snapshot} = Loom.get(i, @context, held)

    {:ok, _} =
      Loom.cancel(i, @context, %{
        schema_version: 1,
        command_id: "stop-held",
        workflow_id: held,
        expected_revision: snapshot.revision,
        reason: "not needed"
      })

    assert status(i, held) == :cancelled
    go(i, first)
    await_waiting(i, next)
    go(i, next)
  end

  test "max_queued bounds the queue and invalid policies are rejected", %{i: i} do
    d = waiting("bounded", Loom.Workflow.flow([], max_running: 1, max_queued: 1))
    first = run!(i, d, "q1", %{})
    await_waiting(i, first)
    _ = run!(i, d, "q2", %{})
    assert {:error, %{code: :flow_queue_full}} = submit(i, d, "q3", %{})
    go(i, first)

    for {flow, reason} <- [
          {%{key: ["a"]}, :flow_limit_required},
          {%{rate: %{limit: 1, period_ms: 1000}, strategy: :cancel_newest},
           :strategy_requires_max_running},
          {%{max_running: 1, strategy: :cancel_in_progress, debounce: %{wait_ms: 10}},
           :debounce_requires_queue},
          {%{debounce: %{wait_ms: 100, max_wait_ms: 50}}, :max_wait_below_wait}
        ] do
      assert {:error, %{reason: ^reason}} = submit(i, waiting("bad", flow), "bad", %{})
    end
  end

  test "child runs follow their definition's flow", %{i: i} do
    child = waiting("child-slot", Loom.Workflow.flow([], max_running: 1))

    parent =
      Loom.Workflow.new("parent", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.child("c1", child, %{})
      |> Loom.Workflow.child("c2", child, %{})

    run = run!(i, parent, "p1", %{})

    children =
      Stream.repeatedly(fn ->
        Process.sleep(20)
        {:ok, list} = Loom.list(i, @context, search: "child-slot")
        list.workflows
      end)
      |> Enum.find(&(length(&1) == 2))

    statuses = Enum.map(children, & &1.status) |> Enum.sort()
    assert statuses == [:held, :running]
    running = Enum.find(children, &(&1.status == :running)).workflow_id
    held = Enum.find(children, &(&1.status == :held)).workflow_id
    go(i, running)
    go(i, held)
    {:ok, _} = await(i, run, :completed)
  end
end
