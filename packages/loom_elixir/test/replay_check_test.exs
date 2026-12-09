# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomReplayCheckTest do
  # A recorded step is replayed against changed code, with no effects, and each
  # kind of change is reported before it would break a real attempt.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # The recorded code (variant :same), and the changes a later version makes.
  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner, variant: v} = options) do
      ran = fn value ->
        send(owner, {:ran, value})
        {:ok, value}
      end

      q = if v == :input, do: "other", else: envelope.input["workflow"]["q"]

      {:ok, hits} =
        Loom.Journal.step(options, "search", :read_only, %{"q" => q}, fn -> ran.(3) end)

      if v == :crash, do: raise("bug in new code")

      if v == :patched and Loom.Journal.patched(options, "audit") do
        {:ok, _} = Loom.Journal.step(options, "audit", :read_only, :null, fn -> ran.(:audit) end)
      end

      charged =
        case v do
          :removed ->
            :none

          _ ->
            key = if v == :renamed, do: "charge-v2", else: "charge"
            effect = if v == :effect, do: :billable, else: :idempotent_mutation

            {:ok, id} =
              Loom.Journal.step(options, key, effect, %{"amount" => 5}, fn -> ran.("c1") end)

            id
        end

      Loom.Operation.result(envelope, :completed, %{"hits" => hits, "charged" => charged})
    end
  end

  # Records a call, then waits for an approval that never comes.
  defmodule Waiter do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      {:ok, _} =
        Loom.Journal.step(options, "draft", :read_only, :null, fn ->
          send(owner, {:ran, :draft})
          {:ok, "text"}
        end)

      {:ok, _} = Loom.Journal.wait(options, "approval", "approved", 600_000)

      {:ok, _} =
        Loom.Journal.step(options, "publish", :idempotent_mutation, :null, fn -> {:ok, 1} end)

      Loom.Operation.result(envelope, :completed, %{})
    end
  end

  # Makes as many calls as the run input asks.
  defmodule Charges do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      ids =
        for n <- 1..envelope.input["step"]["calls"] do
          {:ok, id} =
            Loom.Journal.step(options, "charge-#{n}", :idempotent_mutation, %{"n" => n}, fn ->
              {:ok, "ch-#{n}"}
            end)

          id
        end

      Loom.Operation.result(envelope, :completed, %{"ids" => ids}, receipt_ref: "r")
    end
  end

  # Makes three calls at once, each from its own process.
  defmodule Fanout do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      calls = Map.new(1..3, &{"call-#{&1}", fn -> {:ok, &1} end})
      {:ok, results} = Loom.Journal.parallel(options, :read_only, calls, concurrency: 3)
      Loom.Operation.result(envelope, :completed, results)
    end
  end

  # Records a call, then continues as a new run until turn 2.
  defmodule Session do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      turn = envelope.input["workflow"]["turn"] || 1
      {:ok, _} = Loom.Journal.step(options, "turn", :read_only, :null, fn -> {:ok, turn} end)

      if turn < 2,
        do: Loom.Journal.continue_as_new(options, %{"turn" => turn + 1}),
        else: Loom.Operation.result(envelope, :completed, %{"turns" => turn})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "replay"},
    actor: %{id: "dev", authority_ref: "grant"}
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"agent", "1"} => %{
             module: Agent,
             options: %{owner: self(), variant: :same},
             effect: :read_only,
             journaled: true
           },
           {"charges", "1"} => %{
             module: Charges,
             options: %{},
             effect: :idempotent_mutation,
             journaled: true
           },
           {"fanout", "1"} => %{module: Fanout, options: %{}, effect: :read_only, journaled: true},
           {"session", "1"} => %{
             module: Session,
             options: %{},
             effect: :read_only,
             journaled: true
           },
           {"waiter", "1"} => %{
             module: Waiter,
             options: %{owner: self()},
             effect: :read_only,
             journaled: true
           }
         }}
      )

    %{i: i}
  end

  defp submit(i, operation, id) do
    d =
      Loom.Workflow.new("replay-#{operation}",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 2,
          max_attempts: 1,
          max_duration_ms: 3_600_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("agent", operation, "1")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, %{"q" => "loom"}))

    run
  end

  defp replay(i, run, module, variant) do
    {:ok, report} =
      Loom.Testing.replay(i, @context, run, "agent", module, %{owner: self(), variant: variant})

    report
  end

  test "each change to the code is found against a finished run, and nothing runs", %{i: i} do
    run = submit(i, "agent", "finished")
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert_receive {:ran, 3}
    assert_receive {:ran, "c1"}
    {:ok, before} = Loom.journal(i, @context, run, "agent")

    same = replay(i, run, Agent, :same)
    assert %{status: :ok, completed: true, divergences: [], step_status: :completed} = same
    assert same.requested == ["search", "charge"]
    assert %{outcome: :completed, output: %{"hits" => 3, "charged" => "c1"}} = same.result

    assert %{status: :diverged, divergences: [%{key: "search", reason: :input_changed}]} =
             replay(i, run, Agent, :input)

    assert %{
             status: :diverged,
             divergences: [
               %{
                 key: "charge",
                 reason: :effect_changed,
                 recorded: %{effect: :idempotent_mutation}
               }
             ]
           } = replay(i, run, Agent, :effect)

    assert %{status: :diverged, divergences: [%{key: "charge-v2", reason: :not_recorded}]} =
             replay(i, run, Agent, :renamed)

    assert %{
             status: :diverged,
             completed: true,
             divergences: [%{key: "charge", reason: :not_requested}]
           } =
             replay(i, run, Agent, :removed)

    # A patch marker added where the run had gone on takes the old path.
    assert %{status: :ok, completed: true, requested: ["search", "patch:audit", "charge"]} =
             replay(i, run, Agent, :patched)

    assert %{status: :crashed, completed: false, result: error} = replay(i, run, Agent, :crash)
    assert error =~ "bug in new code"

    refute_receive {:ran, _}, 100
    assert {:ok, ^before} = Loom.journal(i, @context, run, "agent")
    {:ok, still} = Loom.get(i, @context, run)
    assert still.revision == done.revision
  end

  test "a step that continued as a new run replays as completed, with its output", %{i: i} do
    run = submit(i, "session", "session")
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert [%{output: %{"continued_as" => next}}] = done.steps
    assert is_binary(next)

    assert {:ok, report} = Loom.Testing.replay(i, @context, run, "agent", Session, %{})

    assert %{
             status: :ok,
             completed: true,
             divergences: [],
             requested: ["turn", "loom:continue"],
             result: %{"continued_as" => ^next}
           } = report
  end

  test "calls made in parallel replay like any others", %{i: i} do
    run = submit(i, "fanout", "fanout")
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)

    assert {:ok, %{status: :ok, completed: true, divergences: [], requested: requested}} =
             Loom.Testing.replay(i, @context, run, "agent", Fanout, %{})

    assert Enum.sort(requested) == ["call-1", "call-2", "call-3"]
  end

  # A rewind that reuses the journal copies the recorded calls; with a corrected
  # input the new attempt makes fewer of them. Those it never asked for are not
  # its own recording.
  test "a rewound step that made fewer of the copied calls replays without a divergence",
       %{i: i} do
    d =
      Loom.Workflow.new("replay-charges",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 2,
          max_attempts: 1,
          max_duration_ms: 3_600_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("agent", "charges", "1", input: %{"calls" => 3})

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "three", "three", %{}))

    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)

    {:ok, %{workflow_id: again}} =
      Loom.rewind(i, @context, %{
        schema_version: 1,
        command_id: "two",
        workflow_id: run,
        step_id: "agent",
        journal: :reuse,
        step_inputs: [%{step_id: "agent", input: %{"calls" => 2}}]
      })

    {:ok, done} = Loom.Testing.await_status(i, @context, again, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"ids" => ["ch-1", "ch-2"]}

    assert {:ok,
            %{status: :ok, completed: true, divergences: [], requested: ["charge-1", "charge-2"]}} =
             Loom.Testing.replay(i, @context, again, "agent", Charges, %{})
  end

  test "an unfinished run replays to where its recording ends", %{i: i} do
    run = submit(i, "waiter", "waiting")
    assert_receive {:ran, :draft}, 5_000

    Enum.find_value(1..200, fn _ ->
      {:ok, s} = Loom.get(i, @context, run)
      hd(s.steps).status == :waiting_signal || (Process.sleep(25) && nil)
    end)

    assert %{status: :ok, completed: false, stopped_at: "approval", requested: ["draft"]} =
             replay(i, run, Waiter, nil)

    refute_receive {:ran, _}, 100
    assert {:error, %{code: :not_found}} = Loom.Testing.replay(i, @context, run, "nope", Waiter)
  end

  # A breakpoint at a call records where the step waited for the unpause. The
  # engine wrote that entry, not the code: a replay does not ask for it.
  test "a step that waited at a breakpoint replays without a divergence", %{i: i} do
    run = submit(i, "waiter", "paused")
    assert_receive {:ran, :draft}, 5_000

    s =
      Enum.find_value(1..400, fn _ ->
        {:ok, s} = Loom.get(i, @context, run)
        (hd(s.steps).status == :waiting_signal and s) || (Process.sleep(25) && nil)
      end)

    command = &%{schema_version: 1, command_id: &1, workflow_id: run, reason: "replay test"}

    {:ok, _} =
      Loom.set_breakpoints(i, @context, %{
        command_id: "bp-1",
        workflow_id: run,
        breakpoints: [%{step_id: "agent", key_prefix: "publish"}]
      })

    {:ok, s} = Loom.get(i, @context, s.workflow_id)

    {:ok, _} =
      Loom.signal(i, @context, %{
        schema_version: 1,
        command_id: "approve",
        workflow_id: run,
        expected_revision: s.revision,
        step_id: "agent",
        signal_name: "approved",
        value: true
      })

    Enum.find_value(1..400, fn _ ->
      {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "agent")

      Enum.any?(entries, &String.starts_with?(&1.key, "publish#pause:")) ||
        (Process.sleep(25) && nil)
    end) || flunk("the step never waited at publish")

    {:ok, _} =
      Loom.set_breakpoints(i, @context, %{command_id: "bp-off", workflow_id: run, breakpoints: []})

    {:ok, _} = Loom.unpause(i, @context, command.("unpause-1"))
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)

    assert %{status: :ok, completed: true, divergences: [], requested: requested} =
             replay(i, run, Waiter, nil)

    assert requested == ["draft", "approval", "publish"]
  end
end
