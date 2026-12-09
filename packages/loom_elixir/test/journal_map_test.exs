# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomJournalMapTest do
  # A journaled step runs many calls at once, bounded, and fans out child runs;
  # a later attempt replays every finished call instead of running it again.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # Maps over items (two at a time), sleeps so the attempt ends, then maps again:
  # the second attempt must replay the first map. Counters: 1 runs, 2 running, 3 peak.
  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, %{counters: c} = options) do
      case envelope.input["workflow"]["mode"] do
        "map" ->
          double = fn n ->
            :counters.add(c, 1, 1)
            :counters.add(c, 2, 1)
            now = :counters.get(c, 2)
            if now > :counters.get(c, 3), do: :counters.put(c, 3, now)
            Process.sleep(30)
            :counters.sub(c, 2, 1)
            {:ok, n * 2}
          end

          {:ok, doubled} =
            Loom.Journal.map(options, "double", :read_only, [1, 2, 3, 4, 5], double,
              concurrency: 2
            )

          :ok = Loom.Journal.sleep(options, "nap", 50)

          {:ok, again} =
            Loom.Journal.map(options, "double", :read_only, [1, 2, 3, 4, 5], double,
              concurrency: 2
            )

          {:ok, both} =
            Loom.Journal.parallel(options, :read_only, %{
              "a" => fn -> {:ok, "A"} end,
              "b" => fn -> {:ok, "B"} end
            })

          Loom.Operation.result(envelope, :completed, %{
            "doubled" => doubled,
            "again" => again,
            "both" => both
          })

        "fail" ->
          reply =
            Loom.Journal.map(
              options,
              "w",
              :read_only,
              [0, 1, 2, 3],
              fn
                n when n in [1, 3] -> {:error, %{"bad" => n}}
                n -> {:ok, n}
              end,
              concurrency: 4
            )

          Loom.Operation.result(envelope, :completed, %{"reply" => inspect(reply)})

        "settle" ->
          work = fn
            1 -> {:error, %{"bad" => 1}}
            n -> {:ok, n * 10}
          end

          {:ok, all} = Loom.Journal.map(options, "s", :read_only, [0, 1, 2], work, settle: true)

          {:ok, early} =
            Loom.Journal.map(options, "f", :read_only, [0, 1, 2, 3], work,
              settle: true,
              fail_fast: true,
              concurrency: 1
            )

          Loom.Operation.result(envelope, :completed, %{
            "all" => inspect(all),
            "early" => inspect(early)
          })

        "fan" ->
          {:ok, kids} = Loom.Journal.fan_out(options, "kids", "leaf", [%{"n" => 1}, %{"n" => 2}])

          Loom.Operation.result(envelope, :completed, %{
            "outputs" => Enum.map(kids, & &1["output"])
          })
      end
    end
  end

  defmodule Leaf do
    @behaviour Loom.Operation
    def execute(envelope, _),
      do:
        Loom.Operation.result(envelope, :completed, %{"echo" => envelope.input["workflow"]["n"]})
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "map"},
    actor: %{id: "ops", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 8,
    max_attempts: 2,
    max_duration_ms: 3_600_000,
    max_output_bytes: 8192,
    max_cost_microunits: 0
  }

  setup do
    counters = :counters.new(3, [])

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"agent", "1"} => %{
             module: Agent,
             options: %{counters: counters},
             effect: :read_only,
             journaled: true
           },
           {"leaf", "1"} => %{module: Leaf, options: %{}, effect: :read_only}
         }}
      )

    %{i: i, counters: counters}
  end

  defp run(i, mode) do
    leaf =
      Loom.Workflow.new("leaf", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("leaf", "leaf", "1")

    d =
      Loom.Workflow.new("map-#{mode}",
        definition_version: "1",
        policy_version: "1",
        limits: @limits
      )
      |> Loom.Workflow.operation("agent", "agent", "1",
        spawn: %{max_children: 2, definitions: [%{name: "leaf", definition: leaf}]}
      )

    {:ok, %{workflow_id: id}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, mode, mode, %{"mode" => mode}))

    {:ok, done} = Loom.Testing.await_status(i, @context, id, :completed, timeout: 15_000)
    {id, hd(done.steps).output}
  end

  test "items run as bounded concurrent calls and are replayed, not rerun", %{i: i, counters: c} do
    {id, output} = run(i, "map")
    assert output["doubled"] == [2, 4, 6, 8, 10]
    assert output["again"] == [2, 4, 6, 8, 10]
    assert output["both"] == %{"a" => "A", "b" => "B"}
    # Five runs in all across two attempts, never more than two at once.
    assert {:counters.get(c, 1), :counters.get(c, 3)} == {5, 2}

    {:ok, %{entries: entries}} = Loom.journal(i, @context, id, "agent")
    keys = for %{key: "double/" <> _ = k} <- entries, do: k
    assert Enum.sort(keys) == ["double/0", "double/1", "double/2", "double/3", "double/4"]
  end

  test "the first failure is returned after the rest finish", %{i: i} do
    {_, output} = run(i, "fail")
    assert output["reply"] == inspect({:error, %{"bad" => 1}})
  end

  test "settle returns every outcome; fail_fast starts nothing after a failure", %{i: i} do
    {_, output} = run(i, "settle")
    assert output["all"] == inspect([{:ok, 0}, {:error, %{"bad" => 1}}, {:ok, 20}])
    assert output["early"] == inspect([{:ok, 0}, {:error, %{"bad" => 1}}, :skipped, :skipped])
  end

  test "fan_out starts a child per input and joins them in order", %{i: i} do
    {_, output} = run(i, "fan")
    # A child run's output, by its step.
    assert output["outputs"] == [%{"leaf" => %{"echo" => 1}}, %{"leaf" => %{"echo" => 2}}]
  end
end
