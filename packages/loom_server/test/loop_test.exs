# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.LoopTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(:signal, %{actor: %{id: "denied"}}, _, _), do: :deny
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Operation do
    def execute(e, %{owner: owner}) do
      send(owner, {:executed, e.loop.phase, e.loop.iteration})

      result =
        Loom.Operation.result(e, :completed, %{"iteration" => e.loop.iteration})
        |> Map.merge(%{receipt_ref: e.operation_id, usage_microunits: 7})

      if e.loop.phase == :verify do
        input = e.input["workflow"]
        decision = if e.loop.iteration >= input["satisfy_after"], do: :satisfied, else: :repair
        candidate = if input["repeat"], do: 1, else: e.loop.iteration

        digest = fn n ->
          :crypto.hash(:sha256, Integer.to_string(n)) |> Base.encode16(case: :lower)
        end

        Map.put(result, :progress, %{
          candidate_digest: digest.(candidate),
          progress_digest: digest.(candidate),
          decision: decision
        })
      else
        result
      end
    end
  end

  # A loop whose first check dies mid-way (an effect Loom cannot prove finished); inspection shows it
  # safe to run again.
  defmodule Interrupted do
    def execute(e, _) do
      if e.loop.phase == :verify and e.loop.iteration == 1 and not Map.has_key?(e, :retry_of),
        do: raise("interrupted")

      result = Loom.Operation.result(e, :completed, %{"phase" => "#{e.loop.phase}"})
      result = Map.put(result, :receipt_ref, "done-" <> e.operation_id)

      if e.loop.phase == :verify do
        digest = :crypto.hash(:sha256, e.operation_id) |> Base.encode16(case: :lower)

        Map.put(result, :progress, %{
          candidate_digest: digest,
          progress_digest: digest,
          decision: :satisfied
        })
      else
        result
      end
    end

    def inspect(e, _),
      do:
        Loom.Operation.result(e, :safely_retryable, %{"retry" => true})
        |> Map.put(:receipt_ref, "inspected-" <> e.operation_id)
  end

  setup do
    context = %{
      schema_version: 1,
      scope: %{application: "loop", tenant: "test", resource: "runs"},
      actor: %{id: "app", authority_ref: "fixture"}
    }

    operation = %{
      module: Operation,
      options: %{owner: self()},
      effect: :billable,
      reserve_microunits: 10
    }

    options = [
      id: "loop-#{System.unique_integer([:positive])}",
      name: __MODULE__.Instance,
      remote: %{max_outstanding: 16, recovery: :reattach},
      storage: Loom.ServerTestStorage.storage(),
      budget_microunits: 1000,
      authorization: %{module: Policy, options: %{}},
      operations: %{
        {"generate", "1"} => operation,
        {"verify", "1"} => operation,
        {"interrupted", "1"} => %{
          module: Interrupted,
          options: %{},
          effect: :idempotent_mutation,
          reserve_microunits: 1
        }
      }
    ]

    start_supervised!({Loom, options})
    instance = __MODULE__.Instance

    base = Loom.Testing.fixture()

    definition =
      %{
        base
        | name: "loop",
          steps: [],
          limits: %{base.limits | max_steps: 64, max_cost_microunits: 1000}
      }
      |> Loom.Workflow.loop(
        "repair",
        %{operation: "generate", operation_version: "1", input: %{}},
        %{operation: "verify", operation_version: "1", input: %{}},
        max_iterations: 4
      )

    %{instance: instance, context: context, definition: definition, options: options}
  end

  test "bounded native loop stops dispatching after satisfied verification and keeps accounting",
       c do
    {:ok, _} = Loom.Workflow.validate(c.definition)
    command = Loom.Workflow.submission(c.definition, "satisfied", "host", %{"satisfy_after" => 2})
    {:ok, %{workflow_id: id}} = Loom.submit(c.instance, c.context, command)
    assert {:ok, snapshot} = Loom.Testing.await_status(c.instance, c.context, id, :completed)
    assert_receive {:executed, :generate, 1}
    assert_receive {:executed, :verify, 1}
    assert_receive {:executed, :generate, 2}
    assert_receive {:executed, :verify, 2}
    refute_receive {:executed, _, 3}
    assert Enum.sum(Enum.map(snapshot.steps, & &1.attempt_count)) == 4
    assert Enum.find(snapshot.steps, &(&1.id == "repair")).output == %{"iteration" => 2}
    attempts = Enum.flat_map(snapshot.steps, & &1.attempts)
    assert Enum.sum(Enum.map(attempts, & &1.budget.usage_microunits)) == 28
    assert {:ok, %{workflow_id: ^id}} = Loom.submit(c.instance, c.context, command)
    refute_receive {:executed, _, _}
  end

  test "iteration exhaustion and repeated candidates block further effects", c do
    for {key, input, count} <- [
          {"exhausted", %{"satisfy_after" => 99}, 8},
          {"repeat", %{"satisfy_after" => 99, "repeat" => true}, 4}
        ] do
      {:ok, %{workflow_id: id}} =
        Loom.submit(
          c.instance,
          c.context,
          Loom.Workflow.submission(c.definition, key, key, input)
        )

      assert {:ok, snapshot} = Loom.Testing.await_status(c.instance, c.context, id, :failed)
      assert Enum.sum(Enum.map(snapshot.steps, & &1.attempt_count)) == count
    end
  end

  test "named waits consume one signal, preserve its exact replay and enforce the deadline", c do
    definition = %{c.definition | steps: []} |> Loom.Workflow.wait("approval", "reviewed", 2000)

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        c.instance,
        c.context,
        Loom.Workflow.submission(definition, "wait", "wait", %{})
      )

    snapshot = waiting(c, id)

    command = %{
      schema_version: 1,
      workflow_id: id,
      command_id: "signal",
      expected_revision: snapshot.revision,
      step_id: "approval",
      signal_name: "reviewed",
      value: %{"approved" => true}
    }

    assert {:error, _} = Loom.signal(c.instance, c.context, %{command | signal_name: "wrong"})
    denied = put_in(c.context, [:actor, :id], "denied")
    assert {:error, %{code: :forbidden}} = Loom.signal(c.instance, denied, command)
    assert {:ok, reply} = Loom.signal(c.instance, c.context, command)
    assert {:ok, final} = Loom.Testing.await_status(c.instance, c.context, id, :completed)
    assert hd(final.steps).output == %{"approved" => true}
    assert {:ok, ^reply} = Loom.signal(c.instance, c.context, command)

    assert {:error, %{code: :idempotency_conflict}} =
             Loom.signal(c.instance, c.context, %{command | value: %{"approved" => false}})

    assert hd(final.steps).attempt_count == 0

    expired = %{definition | steps: [%{hd(definition.steps) | timeout_ms: 10}]}

    {:ok, %{workflow_id: expired_id}} =
      Loom.submit(
        c.instance,
        c.context,
        Loom.Workflow.submission(expired, "expired", "expired", %{})
      )

    assert {:ok, stopped} = Loom.Testing.await_status(c.instance, c.context, expired_id, :failed)

    assert {:error, _} =
             Loom.signal(c.instance, c.context, %{
               command
               | workflow_id: expired_id,
                 expected_revision: stopped.revision
             })
  end

  test "two racing signals consume the wait once", c do
    definition = %{c.definition | steps: []} |> Loom.Workflow.wait("wait", "ready", 30_000)

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        c.instance,
        c.context,
        Loom.Workflow.submission(definition, "race", "race", %{})
      )

    snapshot = waiting(c, id)

    results =
      1..2
      |> Task.async_stream(fn n ->
        Loom.signal(c.instance, c.context, %{
          schema_version: 1,
          workflow_id: id,
          command_id: "signal-#{n}",
          expected_revision: snapshot.revision,
          step_id: "wait",
          signal_name: "ready",
          value: n
        })
      end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert {:ok, final} = Loom.Testing.await_status(c.instance, c.context, id, :completed)
    assert hd(final.steps).output in [1, 2]
    assert hd(final.steps).attempt_count == 0
  end

  test "native children join their outputs and enforce the ancestor budget", c do
    parent =
      %{c.definition | name: "parent", steps: []}
      |> Loom.Workflow.child("child", c.definition, %{"satisfy_after" => 1})

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        c.instance,
        c.context,
        Loom.Workflow.submission(parent, "parent", "parent", %{})
      )

    assert {:ok, snapshot} = Loom.Testing.await_status(c.instance, c.context, id, :completed)
    step = hd(snapshot.steps)
    assert step.output == %{"repair" => %{"iteration" => 1}}
    assert is_binary(step.child_workflow_id)
    assert step.attempt_count == 0
    assert {:ok, child} = Loom.get(c.instance, c.context, step.child_workflow_id)
    assert child.status == :completed

    limited = %{
      parent
      | limits: %{parent.limits | max_cost_microunits: 17},
        steps: [%{hd(parent.steps) | input: %{"satisfy_after" => 4}}]
    }

    {:ok, %{workflow_id: stopped}} =
      Loom.submit(
        c.instance,
        c.context,
        Loom.Workflow.submission(limited, "limited", "limited", %{})
      )

    assert {:ok, snapshot} = Loom.Testing.await_status(c.instance, c.context, stopped, :failed)
    {:ok, child} = Loom.get(c.instance, c.context, hd(snapshot.steps).child_workflow_id)
    attempts = Enum.flat_map(child.steps, & &1.attempts)
    assert Enum.any?(attempts, &(&1.budget.reason == :ancestor_budget_exhausted))

    usage =
      for a <- attempts, is_integer(a.budget.usage_microunits), do: a.budget.usage_microunits

    assert Enum.sum(usage) == 14
  end

  test "an uncertain effect in a child is recovered inside the child, then the parent joins", c do
    step = %{operation: "interrupted", operation_version: "1", input: %{}}

    child =
      %{c.definition | steps: [], limits: %{c.definition.limits | max_attempts: 3}}
      |> Loom.Workflow.loop("repair", step, step, max_iterations: 2)

    parent =
      %{c.definition | name: "parent", steps: []} |> Loom.Workflow.child("child", child, %{})

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        c.instance,
        c.context,
        Loom.Workflow.submission(parent, "recover", "parent", %{})
      )

    # The child suspends on its uncertain check, and so does the parent's join.
    child_id = child_id(c, id)

    {:ok, suspended} = Loom.Testing.await_status(c.instance, c.context, child_id, :suspended)
    {:ok, _} = Loom.Testing.await_status(c.instance, c.context, id, :suspended)
    check = Enum.find(suspended.steps, &(&1.id == "@loop/repair/1/verify"))
    [attempt] = check.attempts

    command = Loom.Workflow.reconciliation(suspended, check.id, attempt.attempt_id, "inspect")
    assert {:ok, _} = Loom.reconcile(c.instance, c.context, command)
    eligible = eventually(fn -> retry_eligible(c, child_id) end)

    retry =
      Loom.Workflow.retry(eligible, check.id, attempt.attempt_id, "retry-check")

    # The retried check runs although the parent is still suspended, and the child completes.
    assert {:ok, _} = Loom.retry(c.instance, c.context, retry)
    assert {:ok, done} = Loom.Testing.await_status(c.instance, c.context, child_id, :completed)

    assert [%{status: :superseded}, %{status: :completed}] =
             Enum.find(done.steps, &(&1.id == "@loop/repair/1/verify")).attempts

    # The parent resumes once the child has settled and joins its output.
    {:ok, held} = Loom.get(c.instance, c.context, id)
    assert held.status == :suspended
    assert {:ok, _} = Loom.resume(c.instance, c.context, Loom.Workflow.resumption(held, "join"))
    assert {:ok, joined} = Loom.Testing.await_status(c.instance, c.context, id, :completed)
    assert hd(joined.steps).output == %{"repair" => %{"phase" => "verify"}}
  end

  defp retry_eligible(c, id) do
    {:ok, run} = Loom.get(c.instance, c.context, id)
    if run.continuation.retry.eligible, do: run, else: false
  end

  defp eventually(fun, tries \\ 200) do
    case fun.() do
      false when tries > 0 ->
        Process.sleep(10)
        eventually(fun, tries - 1)

      false ->
        flunk("condition not met")

      value ->
        value
    end
  end

  test "parent cancellation propagates to a waiting child before the parent settles", c do
    child = %{c.definition | steps: []} |> Loom.Workflow.wait("signal", "continue", 30_000)
    parent = %{c.definition | steps: []} |> Loom.Workflow.child("child", child, %{})

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        c.instance,
        c.context,
        Loom.Workflow.submission(parent, "cancel-parent", "parent", %{})
      )

    child_id = child_id(c, id)
    waiting(c, child_id)
    {:ok, before} = Loom.get(c.instance, c.context, id)

    {:ok, _} =
      Loom.cancel(c.instance, c.context, Loom.Workflow.cancellation(before, "cancel", "test"))

    assert {:ok, _} = Loom.Testing.await_status(c.instance, c.context, id, :cancelled)
    assert {:ok, %{status: :cancelled}} = Loom.get(c.instance, c.context, child_id)
  end

  @tag :postgres
  test "restart preserves child identity and the original named-wait deadline", c do
    child = %{c.definition | steps: []} |> Loom.Workflow.wait("review", "reviewed", 30_000)
    parent = %{c.definition | steps: []} |> Loom.Workflow.child("child", child, %{})
    command = Loom.Workflow.submission(parent, "restart-child", "parent", %{})
    {:ok, %{workflow_id: id}} = Loom.submit(c.instance, c.context, command)
    child_id = child_id(c, id)
    before = waiting(c, child_id)
    deadline = hd(before.steps).wait_deadline_unix_ms
    stop_supervised!({Loom.Instance, c.options[:id]})
    start_supervised!({Loom, c.options})
    after_restart = waiting(c, child_id)
    assert hd(after_restart.steps).wait_deadline_unix_ms == deadline
    assert child_id(c, id) == child_id

    assert {:ok, _} =
             signal_after_reattach(c, %{
               schema_version: 1,
               workflow_id: child_id,
               command_id: "reviewed",
               expected_revision: after_restart.revision,
               step_id: "review",
               signal_name: "reviewed",
               value: %{"approved" => true}
             })

    assert {:ok, joined} = Loom.Testing.await_status(c.instance, c.context, id, :completed)
    assert hd(joined.steps).output == %{"review" => %{"approved" => true}}
    assert {:ok, %{workflow_id: ^id}} = Loom.submit(c.instance, c.context, command)
  end

  defp signal_after_reattach(c, command, remaining \\ 10) do
    case Loom.signal(c.instance, c.context, command) do
      {:error, %{code: :stale_revision}} when remaining > 0 ->
        {:ok, current} = Loom.get(c.instance, c.context, command.workflow_id)
        assert hd(current.steps).status == :waiting_signal
        signal_after_reattach(c, %{command | expected_revision: current.revision}, remaining - 1)

      result ->
        result
    end
  end

  defp child_id(c, id, tries \\ 100)
  defp child_id(_, _, 0), do: flunk("child was not created")

  defp child_id(c, id, tries) do
    {:ok, snapshot} = Loom.get(c.instance, c.context, id)
    child = hd(snapshot.steps).child_workflow_id

    if child && match?({:ok, _}, Loom.get(c.instance, c.context, child)),
      do: child,
      else:
        (
          Process.sleep(10)
          child_id(c, id, tries - 1)
        )
  end

  defp waiting(c, id, tries \\ 100)
  defp waiting(_, _, 0), do: flunk("wait was not reached")

  defp waiting(c, id, tries) do
    {:ok, snapshot} = Loom.get(c.instance, c.context, id)

    if Enum.any?(snapshot.steps, &(&1.status == :waiting_signal)),
      do: snapshot,
      else:
        (
          Process.sleep(10)
          waiting(c, id, tries - 1)
        )
  end

  test "expanded graph limits, operation registry and generated ID collisions are validated", c do
    too_small = put_in(c.definition.limits.max_steps, 3)
    assert {:error, _} = Loom.Workflow.validate(too_small)

    unknown =
      put_in(c.definition.steps, [put_in(hd(c.definition.steps).generate.operation, "missing")])

    assert {:error, _} =
             Loom.submit(
               c.instance,
               c.context,
               Loom.Workflow.submission(unknown, "bad", "bad", %{})
             )

    clash = %{hd(Loom.Testing.fixture().steps) | id: "@loop/repair/1/generate", dependencies: []}

    assert {:error, _} =
             Loom.Workflow.validate(%{c.definition | steps: c.definition.steps ++ [clash]})
  end
end
