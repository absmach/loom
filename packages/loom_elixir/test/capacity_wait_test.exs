# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.CapacityWaitTest do
  # `capacity: %{when_full: :wait}`: steps beyond the limits of outstanding operations
  # wait for room instead of being refused.
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Operation do
    def execute(e, %{owner: owner}) do
      send(owner, {:started, self(), e.input["workflow"]["n"]})
      receive(do: (:go -> :ok))
      Loom.Operation.result(e, :completed, %{}, receipt_ref: "done")
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "wait", tenant: "t", resource: "r"},
    actor: %{id: "operator", authority_ref: "grant"}
  }
  @limits %{
    max_steps: 4,
    max_attempts: 4,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  defp unique, do: Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

  defp options(extra) do
    local = %{module: Operation, options: %{owner: self()}, effect: :read_only}
    remote = %{module: Loom.Workers, dispatch: :remote, effect: :read_only, options: %{}}

    Keyword.merge(
      [
        id: "wait-" <> unique(),
        storage: Loom.PostgresTestStorage.storage(),
        authorization: %{module: Policy, options: %{}},
        operations: %{{"local", "1"} => local, {"remote", "1"} => remote}
      ],
      extra
    )
  end

  defp definition(operation, steps \\ 1) do
    d =
      Loom.Workflow.new("w", definition_version: "1", policy_version: "1", limits: @limits)

    Enum.reduce(1..steps, d, fn n, d ->
      after_ = if n == 1, do: [], else: [dependencies: ["s#{n - 1}"]]
      Loom.Workflow.operation(d, "s#{n}", operation, "1", after_)
    end)
  end

  defp submit(i, definition, n, options \\ []) do
    command = Loom.Workflow.submission(definition, unique(), unique(), %{"n" => n}, options)
    {:ok, %{workflow_id: id}} = Loom.submit(i, @context, command)
    id
  end

  defp step(i, id) do
    {:ok, run} = Loom.get(i, @context, id)
    hd(run.steps)
  end

  defp waits(i, id), do: until(fn -> step(i, id)[:waiting_for_capacity] end)

  defp until(fun, tries \\ 500) do
    case fun.() do
      r when r in [nil, false] and tries > 0 -> Process.sleep(10) && until(fun, tries - 1)
      r when r in [nil, false] -> flunk("did not happen")
      r -> r
    end
  end

  defp started do
    assert_receive {:started, pid, n}, 5000
    {pid, n}
  end

  defp done(i, id), do: Loom.Testing.await_status(i, @context, id, :completed)

  test "steps wait for room: by priority, and begun runs before new ones" do
    i = start_supervised!({Loom, options(capacity: %{max_outstanding: 1, when_full: :wait})})
    first = submit(i, definition("local", 2), 1)
    {pid, 1} = started()

    second = submit(i, definition("local"), 2)
    assert %{reason: :outstanding_limit_reached, since_unix_ms: _} = waits(i, second)
    third = submit(i, definition("local"), 3)
    waits(i, third)
    urgent = submit(i, definition("local"), 4, priority: :high)
    waits(i, urgent)
    refute_receive {:started, _, _}, 300

    # The first run's second step is of the same priority as the others, and older.
    order =
      for _ <- 1..4, reduce: {pid, []} do
        {pid, order} ->
          send(pid, :go)
          {pid, n} = started()
          refute_receive {:started, _, _}, 50
          {pid, [n | order]}
      end

    {pid, order} = order
    send(pid, :go)
    assert Enum.reverse(order) in [[4, 1, 2, 3], [1, 4, 2, 3]]
    for id <- [first, second, third, urgent], do: done(i, id)

    {:ok, %{events: events}} = Loom.events(i, @context, third)
    assert 1 == Enum.count(events, &(&1.type == "operation_waiting_for_capacity"))
    {:ok, run} = Loom.get(i, @context, third)
    refute Map.has_key?(hd(run.steps), :waiting_for_capacity)
  end

  test "a waiting run can be cancelled or paused, and a closed limit holds every step" do
    i = start_supervised!({Loom, options(capacity: %{max_outstanding: 0, when_full: :wait})})
    ids = for n <- 1..5, do: submit(i, definition("local"), n)
    for id <- ids, do: waits(i, id)
    [cancelled, paused | rest] = ids

    for {id, change} <- [{cancelled, &Loom.cancel/3}, {paused, &Loom.pause/3}] do
      {:ok, run} = Loom.get(i, @context, id)

      command = %{
        schema_version: 1,
        command_id: unique(),
        workflow_id: id,
        expected_revision: run.revision,
        reason: "test"
      }

      assert {:ok, _} = change.(i, @context, command)
    end

    Loom.Testing.await_status(i, @context, cancelled, :cancelled)
    {:ok, current} = Loom.outstanding_capacity(i, @context)

    {:ok, _} =
      Loom.set_outstanding_capacity(i, @context, %{
        schema_version: 1,
        command_id: unique(),
        expected_revision: current.revision,
        max_outstanding: 1,
        reason: "open"
      })

    for n <- [3, 4, 5] do
      assert {pid, ^n} = started()
      send(pid, :go)
    end

    for id <- rest, do: done(i, id)
    refute_receive {:started, _, _}, 300
  end

  test "a restarted instance still has its waiting steps wait" do
    options = options(capacity: %{max_outstanding: 0, when_full: :wait})

    if options[:storage] != :ets do
      i = start_supervised!({Loom, options})
      id = submit(i, definition("local"), 1)
      %{since_unix_ms: since} = waits(i, id)
      :ok = stop_supervised({Loom.Instance, options[:id]})
      i = start_supervised!({Loom, options})
      assert %{since_unix_ms: ^since} = waits(i, id)
    end
  end

  test "remote steps wait, except in a run that another run waits for" do
    i =
      start_supervised!(
        {Loom, options(remote: %{max_outstanding: 1}, capacity: %{when_full: :wait})}
      )

    offered = submit(i, definition("remote"), 1)
    until(fn -> step(i, offered).status == :running end)
    waiting = submit(i, definition("remote"), 2)
    assert %{reason: :remote_limit_reached} = waits(i, waiting)

    parent =
      Loom.Workflow.new("p", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.child("c", %{definition("remote") | name: "called"}, %{})

    submit(i, parent, 3)

    until(fn ->
      {:ok, %{workflows: rows}} = Loom.list(i, @context, name: "called")
      rows != [] and step(i, hd(rows).workflow_id).status == :running
    end)

    assert step(i, waiting).waiting_for_capacity
  end

  test "without it, they are refused as before" do
    i = start_supervised!({Loom, options(capacity: %{max_outstanding: 0})})
    id = submit(i, definition("local"), 1)
    Loom.Testing.await_status(i, @context, id, :failed)
  end
end
