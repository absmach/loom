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
        {"work", "1"} => %{module: Work, options: %{owner: self()}, effect: :read_only}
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
end
