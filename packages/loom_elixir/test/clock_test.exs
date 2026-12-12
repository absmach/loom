# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomClockTest do
  # Virtual time: sleeps, wait timeouts and deadlines pass when the clock is
  # advanced, or automatically while nothing else can run.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Record do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:ran, envelope.input["step"]["name"], Loom.Clock.status().now_unix_ms})
      Loom.Operation.result(envelope, :completed, %{})
    end
  end

  # Runs until the test lets it finish.
  defmodule Held do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:held, self()})
      receive do: (:finish -> Loom.Operation.result(envelope, :completed, %{}))
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "clock"},
    actor: %{id: "user", authority_ref: "grant"}
  }
  @day 86_400_000

  setup do
    Loom.Clock.virtual()
    on_exit(fn -> :loom_clock.virtual(false) end)

    i =
      start_supervised!(
        {Loom,
         id: "clock-#{System.unique_integer([:positive])}",
         storage: :ets,
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"fixture.record", "1"} => %{
             module: Record,
             options: %{owner: self()},
             effect: :read_only
           },
           {"fixture.held", "1"} => %{
             module: Held,
             options: %{owner: self()},
             effect: :read_only
           }
         }}
      )

    %{i: i}
  end

  defp base(name, steps) do
    Enum.reduce(
      steps,
      Loom.Workflow.new(name,
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 8,
          max_attempts: 2,
          max_duration_ms: 7 * @day,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      ),
      fn
        {:sleep, id, ms, deps}, w ->
          Loom.Workflow.sleep(w, id, ms, dependencies: deps)

        {:wait, id, ms}, w ->
          Loom.Workflow.wait(w, id, "go", ms, [], on_timeout: :continue)

        {id, deps}, w ->
          Loom.Workflow.operation(w, id, "fixture.record", "1",
            dependencies: deps,
            input: %{"name" => id}
          )
      end
    )
  end

  defp submit(i, wf, id) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(wf, id, id, %{}))

    run
  end

  defp step(snapshot, id), do: Enum.find(snapshot.steps, &(&1.id == id))

  defp await_step(i, run, id, status, tries \\ 300) do
    {:ok, snapshot} = Loom.get(i, @context, run)

    cond do
      step(snapshot, id).status == status -> {:ok, snapshot}
      tries == 0 -> {:error, step(snapshot, id).status}
      true -> Process.sleep(10) && await_step(i, run, id, status, tries - 1)
    end
  end

  test "a run waits on time only once its sleep is armed", %{i: i} do
    run =
      submit(
        i,
        base("arming", [])
        |> Loom.Workflow.operation("held", "fixture.held", "1")
        |> Loom.Workflow.sleep("nap", @day, dependencies: ["held"]),
        "arming"
      )

    assert_receive {:held, code}, 5_000
    # Only the run's deadline is armed.
    assert Loom.Clock.status().timers == 1

    # The sleep is committed, and its step stuck arming the timer: a skip now
    # would jump to the run's deadline.
    :ok = :sys.suspend(:loom_clock)

    asked =
      try do
        send(code, :finish)
        await_step(i, run, "nap", :sleeping)
        asked = Task.async(fn -> Loom.Clock.waits_on_time?(i, run) end)
        refute Task.yield(asked, 300)
        asked
      after
        :sys.resume(:loom_clock)
      end

    assert Task.await(asked)
    {:ok, _} = Loom.Clock.skip()
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed)
    assert step(done, "nap").status == :completed
  end

  # An Erlang timer reaches about 49 days: longer sleeps, waits and deadlines are
  # armed a day at a time, and a run may last a year.
  test "a run lasting most of a year sleeps 60 days and waits 200", %{i: i} do
    long =
      Loom.Workflow.new("long",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 4,
          max_attempts: 2,
          max_duration_ms: 365 * @day,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.sleep("nap", 60 * @day)
      |> Loom.Workflow.wait("hold", "go", 200 * @day, ["nap"], on_timeout: :continue)
      |> Loom.Workflow.operation("after", "fixture.record", "1",
        dependencies: ["hold"],
        input: %{"name" => "after"}
      )

    start = Loom.Clock.status().now_unix_ms
    run = submit(i, long, "long")
    {:ok, _} = await_step(i, run, "nap", :sleeping)
    {:ok, _} = Loom.Clock.advance(60 * @day)
    {:ok, _} = await_step(i, run, "hold", :waiting_signal)
    refute_receive {:ran, "after", _}, 100
    {:ok, _} = Loom.Clock.advance(200 * @day)
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 5_000)
    assert_receive {:ran, "after", at}
    assert at - start >= 260 * @day
  end

  test "a sleep longer than a year, or a run, is refused", %{i: i} do
    too_long =
      Loom.Workflow.new("too-long",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 4,
          max_attempts: 2,
          max_duration_ms: 366 * @day,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.sleep("nap", @day)

    assert {:error, _} =
             Loom.submit(i, @context, Loom.Workflow.submission(too_long, "x", "x", %{}))

    sleepy = base("sleepy-year", [{:sleep, "nap", 366 * @day, []}])
    assert {:error, _} = Loom.submit(i, @context, Loom.Workflow.submission(sleepy, "y", "y", %{}))
  end

  test "advancing the clock ends a day-long sleep and an hour-long wait at once", %{i: i} do
    run = submit(i, base("sleepy", [{:sleep, "nap", @day, []}, {"after", ["nap"]}]), "sleepy")
    {:ok, _} = await_step(i, run, "nap", :sleeping)
    refute_receive {:ran, "after", _}, 100

    start = Loom.Clock.status().now_unix_ms
    {:ok, _} = Loom.Clock.advance(@day)
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 5_000)
    assert_receive {:ran, "after", at}
    assert at - start >= @day
    assert step(done, "nap").output["woke_at_unix_ms"] >= start + @day

    waiting = submit(i, base("waiting", [{:wait, "hold", 3_600_000}]), "waiting")
    {:ok, _} = await_step(i, waiting, "hold", :waiting_signal)
    {:ok, _} = Loom.Clock.advance(3_600_000)
    {:ok, timed_out} = Loom.Testing.await_status(i, @context, waiting, :completed, timeout: 5_000)
    assert step(timed_out, "hold").output == %{"timed_out" => true}
  end

  test "automatic skipping runs six days of sleeps in moments", %{i: i} do
    start_supervised!(Loom.Clock.auto_skip(i))
    started = System.monotonic_time(:millisecond)
    virtual = Loom.Clock.status().now_unix_ms

    wf =
      base("week", [
        {"first", []},
        {:sleep, "week", 5 * @day, ["first"]},
        {"second", ["week"]},
        {:sleep, "day", @day, ["second"]},
        {"third", ["day"]}
      ])

    run = submit(i, wf, "week")
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert System.monotonic_time(:millisecond) - started < 5_000
    assert_receive {:ran, "first", _}
    assert_receive {:ran, "second", second}
    assert_receive {:ran, "third", third}
    assert second - virtual >= 5 * @day and third - second >= @day
  end

  test "automatic skipping ends a first-step sleep before the run's deadline", %{i: i} do
    start_supervised!(Loom.Clock.auto_skip(i))

    wf =
      Loom.Workflow.new("nap-first",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 2,
          max_attempts: 1,
          max_duration_ms: @day,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.sleep("nap", 3_600_000)

    run = submit(i, wf, "nap-first")
    result = Loom.Testing.await_status(i, @context, run, :completed, timeout: 5_000)
    {:ok, snapshot} = Loom.get(i, @context, run)
    assert snapshot.status == :completed
    assert {:ok, _} = result
  end

  test "advancing needs virtual time and a bounded amount" do
    assert {:error, :invalid_advance} = Loom.Clock.advance(-1)
    :loom_clock.virtual(false)
    assert {:error, :real_clock} = Loom.Clock.advance(1)
    assert %{mode: :real} = Loom.Clock.status()
  end
end
