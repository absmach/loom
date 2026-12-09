# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomContinueAsNewTest do
  # A long agent or session continues as a new run of the same definition, with
  # fresh journal and deadline, instead of reaching the journal's limits.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # Each run handles one turn; turns 1 and 2 continue, turn 3 finishes.
  defmodule Session do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      turn = envelope.input["workflow"]["turn"]

      {:ok, _} =
        Loom.Journal.step(options, "reply/#{turn}", :read_only, fn -> {:ok, %{"turn" => turn}} end)

      if turn < 3 do
        Loom.Journal.continue_as_new(options, %{
          "turn" => turn + 1,
          "history" => "summary #{turn}"
        })
      else
        Loom.Operation.result(envelope, :completed, %{"final" => turn})
      end
    end
  end

  # Starts its successor, then waits for the test before finishing the step.
  defmodule HeldSession do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      if envelope.input["workflow"]["turn"] == 1 do
        {:ok, %{state: :completed, result: %{workflow_id: next}}} =
          options.loom_journal.(%{
            action: :begin_entry,
            key: "loom:continue",
            kind: :continue,
            input: %{"turn" => 2}
          })

        send(owner, {:continued, next, self()})
        receive do: (:go -> throw({:loom_journal_continue, next}))
      else
        Loom.Operation.result(envelope, :completed, %{"final" => 2})
      end
    end
  end

  # Waits for the test before continuing, so a definition pause can land first.
  defmodule GateSession do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      if envelope.input["workflow"]["turn"] == 1 do
        send(owner, {:ready, self()})
        receive do: (:go -> :ok)
        Loom.Journal.continue_as_new(options, %{"turn" => 2})
      else
        Loom.Operation.result(envelope, :completed, %{"final" => 2})
      end
    end
  end

  defmodule Echo do
    @behaviour Loom.Operation
    def execute(envelope, _), do: Loom.Operation.result(envelope, :completed, %{"ok" => true})
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "sessions"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         fault_injection: true,
         operations: %{
           {"chat.session", "1"} => %{
             module: Session,
             options: %{},
             effect: :read_only,
             journaled: true
           },
           {"echo", "1"} => %{module: Echo, options: %{}, effect: :read_only},
           {"gate.session", "1"} => %{
             module: GateSession,
             options: %{owner: self()},
             effect: :read_only,
             journaled: true
           },
           {"held.session", "1"} => %{
             module: HeldSession,
             options: %{owner: self()},
             effect: :read_only,
             journaled: true
           }
         }}
      )

    %{i: i}
  end

  test "a run continues as new runs of the same definition until it finishes", %{i: i} do
    definition =
      Loom.Workflow.new("session",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 1,
          max_attempts: 2,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("turn", "chat.session", "1")

    {:ok, %{workflow_id: first}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, "s1", "s1", %{"turn" => 1}))

    chain =
      Enum.reduce(1..3, [first], fn _, [current | _] = acc ->
        {:ok, done} = Loom.Testing.await_status(i, @context, current, :completed, timeout: 10_000)

        case hd(done.steps).output do
          %{"continued_as" => next} -> [next | acc]
          %{"final" => 3} -> acc
        end
      end)
      |> Enum.reverse()

    assert length(chain) == 3
    [_, second, third] = chain

    {:ok, s} = Loom.get(i, @context, second)
    assert s.continued_from == first
    {:ok, t} = Loom.get(i, @context, third)
    assert t.continued_from == second
    assert hd(t.steps).output == %{"final" => 3}
    {:ok, f} = Loom.get(i, @context, first)
    assert f.continued_from == :null
  end

  @limits %{
    max_steps: 2,
    max_attempts: 2,
    max_duration_ms: 60_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  defp new(name),
    do: Loom.Workflow.new(name, definition_version: "1", policy_version: "1", limits: @limits)

  defp children(i, name) do
    Enum.find_value(1..400, fn _ ->
      {:ok, %{workflows: list}} = Loom.list(i, @context, search: name)
      (list != [] && list) || (Process.sleep(25) && nil)
    end)
  end

  # Where a run came from is its own: a run started by a continued run is not
  # itself a continuation, and a run continued from a child is not a child.
  test "a continued run's children are not continuations themselves", %{i: i} do
    d =
      new("lineage")
      |> Loom.Workflow.operation("turn", "chat.session", "1")
      |> Loom.Workflow.child(
        "kid",
        new("lineage-kid") |> Loom.Workflow.operation("e", "echo", "1"),
        %{},
        ["turn"]
      )

    {:ok, %{workflow_id: first}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "l1", "l1", %{"turn" => 2}))

    {:ok, done} = Loom.Testing.await_status(i, @context, first, :completed, timeout: 10_000)
    %{"continued_as" => second} = hd(done.steps).output
    {:ok, _} = Loom.Testing.await_status(i, @context, second, :completed, timeout: 10_000)

    kids = children(i, "lineage-kid")

    for %{workflow_id: kid} <- kids do
      {:ok, k} = Loom.Testing.await_status(i, @context, kid, :completed, timeout: 10_000)
      assert k.continued_from == :null
    end
  end

  test "a child run continues as new; the successor is a run of its own", %{i: i} do
    session = new("child-session") |> Loom.Workflow.operation("turn", "chat.session", "1")
    d = new("holder") |> Loom.Workflow.child("kid", session, %{"turn" => 2})

    {:ok, %{workflow_id: parent}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "h1", "h1", %{}))

    {:ok, _} = Loom.Testing.await_status(i, @context, parent, :completed, timeout: 10_000)
    runs = children(i, "child-session")

    [kid] =
      for %{workflow_id: id} = r <- runs,
          Loom.get(i, @context, id) |> elem(1) |> Map.get(:continued_from) == :null,
          do: r.workflow_id

    {:ok, k} = Loom.get(i, @context, kid)
    %{"continued_as" => next} = hd(k.steps).output

    {:ok, n} = Loom.Testing.await_status(i, @context, next, :completed, timeout: 10_000)
    assert n.continued_from == kid
    assert hd(n.steps).output == %{"final" => 3}
  end

  # Cancelling a run whose step started its successor but did not finish
  # continuing stops the successor too: the session was cancelled.
  test "cancelling a run mid-continuation cancels the successor it started", %{i: i} do
    d =
      new("cut")
      |> Loom.Workflow.operation("turn", "held.session", "1")
      |> Loom.Workflow.wait("hold", "go", 60_000, ["turn"])

    {:ok, %{workflow_id: first}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "c1", "c1", %{"turn" => 1}))

    assert_receive {:continued, next, worker}, 5_000
    {:ok, s} = Loom.get(i, @context, first)
    assert hd(s.steps).status != :completed

    {:ok, _} = Loom.cancel(i, @context, Loom.Workflow.cancellation(s, "stop", "user"))
    {:ok, _} = Loom.Testing.await_status(i, @context, first, :cancelled, timeout: 10_000)
    {:ok, n} = Loom.Testing.await_status(i, @context, next, :cancelled, timeout: 10_000)
    assert n.continued_from == first
    send(worker, :go)
  end

  # A run that stops because another step was rejected (or failed) stops its
  # half-started successor the same way a cancel does.
  test "a run stopped by a rejected gate mid-continuation cancels the successor", %{i: i} do
    d =
      Loom.Workflow.new("rejected",
        definition_version: "1",
        policy_version: "1",
        limits: %{@limits | max_steps: 3}
      )
      |> Loom.Workflow.operation("turn", "held.session", "1")
      |> Loom.Workflow.wait("hold", "go", 60_000, ["turn"])
      |> Loom.Workflow.gate("review", "review")

    {:ok, %{workflow_id: first}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "r1", "r1", %{"turn" => 1}))

    assert_receive {:continued, next, worker}, 5_000
    {:ok, s} = Loom.Testing.await_status(i, @context, first, :waiting_for_approval)
    assert Enum.find(s.steps, &(&1.id == "turn")).status != :completed

    {:ok, command} = Loom.Workflow.decision(s, "review", "no", :reject, "r")
    {:ok, _} = Loom.decide_gate(i, @context, command)
    {:ok, _} = Loom.Testing.await_status(i, @context, first, :rejected, timeout: 10_000)
    {:ok, n} = Loom.Testing.await_status(i, @context, next, :cancelled, timeout: 10_000)
    assert n.continued_from == first
    send(worker, :go)
  end

  test "a successor whose predecessor finished continuing outlives its cancel", %{i: i} do
    d =
      new("handover")
      |> Loom.Workflow.operation("turn", "chat.session", "1")
      |> Loom.Workflow.wait("hold", "go", 60_000)

    {:ok, %{workflow_id: first}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "h1", "h1", %{"turn" => 2}))

    next =
      Enum.find_value(1..400, fn _ ->
        {:ok, s} = Loom.get(i, @context, first)

        case hd(s.steps) do
          %{status: :completed, output: %{"continued_as" => next}} -> next
          _ -> Process.sleep(25) && nil
        end
      end)

    {:ok, s} = Loom.get(i, @context, first)
    {:ok, _} = Loom.cancel(i, @context, Loom.Workflow.cancellation(s, "stop", "user"))
    {:ok, _} = Loom.Testing.await_status(i, @context, first, :cancelled, timeout: 10_000)
    Process.sleep(300)
    {:ok, n} = Loom.get(i, @context, next)
    refute n.status == :cancelled
  end

  # Pausing a definition holds or refuses new runs, never one already admitted:
  # a successor continues its run, so it starts even when the pause rejects.
  test "a run continues as new while its definition is paused", %{i: i} do
    d = new("paused-session") |> Loom.Workflow.operation("turn", "gate.session", "1")

    {:ok, %{workflow_id: first}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "ps", "ps", %{"turn" => 1}))

    assert_receive {:ready, session}, 5_000
    {:ok, current} = Loom.definition_pause(i, @context, "paused-session")

    {:ok, _} =
      Loom.set_definition_pause(i, @context, %{
        command_id: "reject",
        name: "paused-session",
        expected_revision: current.revision,
        paused: true,
        mode: :reject,
        reason: "incident"
      })

    send(session, :go)
    {:ok, done} = Loom.Testing.await_status(i, @context, first, :completed, timeout: 10_000)
    assert %{"continued_as" => next} = hd(done.steps).output
    {:ok, last} = Loom.Testing.await_status(i, @context, next, :completed, timeout: 10_000)
    assert last.continued_from == first

    # A new run of the definition is still refused.
    assert {:error, %{code: :definition_paused}} =
             Loom.submit(i, @context, Loom.Workflow.submission(d, "new", "new", %{"turn" => 2}))
  end
end
