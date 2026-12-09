# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomSuspendedChildTest do
  # A parent stops toward suspended when its child run suspends (here: the
  # child's remote worker started and was lost). Stopping cancels the parent's
  # remote sibling that no worker had started, with Loom's not-started proof.
  # Once the child run has ended, the parent can always go on or end: resume
  # treats the not-started attempt as having no effect, and cancel looks at the
  # child run itself, not only at the parent's (uncertain) step.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule NeverHere do
    @behaviour Loom.Operation
    def execute(_, _), do: raise("a remote step ran in the instance")
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "suspended-child"},
    actor: %{id: "operator", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 8,
    max_attempts: 3,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         [
           id: Loom.PostgresTestStorage.id(),
           storage: Loom.PostgresTestStorage.storage(),
           authorization: %{module: Policy, options: %{}},
           operations: %{
             {"remote", "1"} => %{
               module: NeverHere,
               options: %{},
               effect: :idempotent_mutation,
               dispatch: :remote,
               lease_ms: 3000
             }
           }
         ]}
      )

    child =
      Loom.Workflow.new("lost-child",
        definition_version: "1",
        policy_version: "1",
        limits: @limits
      )
      |> Loom.Workflow.operation("w", "remote", "1", input: %{})

    parent =
      Loom.Workflow.new("parent", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.child("c", child, %{})
      |> Loom.Workflow.operation("r", "remote", "1", input: %{})

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(parent, "p", "p", %{}))

    kid = child_run(i)

    # The child's worker starts its attempt and is never heard from again.
    lost = %{workflow_id: kid, attempt_id: offered(i, kid), claim_id: "lost"}
    assert {:ok, _} = Loom.Workers.claim(i, @context, lost)
    assert {:ok, _} = Loom.Workers.start(i, @context, lost)
    {:ok, _} = Loom.Testing.await_status(i, @context, kid, :suspended, timeout: 10_000)
    {:ok, snap} = Loom.Testing.await_status(i, @context, run, :suspended, timeout: 10_000)

    assert step(snap, "c").status == :uncertain
    assert [%{status: :cancelled}] = step(snap, "r").attempts

    %{i: i, run: run, kid: kid}
  end

  defp child_run(i) do
    Enum.find_value(1..200, fn _ ->
      {:ok, list} = Loom.list(i, @context, search: "lost-child")

      case list.workflows do
        [%{workflow_id: id}] -> id
        _ -> Process.sleep(25) && nil
      end
    end) || flunk("no child run")
  end

  defp offered(i, run) do
    Enum.find_value(1..200, fn _ ->
      case Loom.Workers.pending(i, @context, %{workflow_id: run}) do
        {:ok, %{attempts: [%{attempt_id: a}]}} -> a
        _ -> Process.sleep(50) && nil
      end
    end) || flunk("no attempt offered")
  end

  defp step(snap, id), do: Enum.find(snap.steps, &(&1.id == id))

  defp resolve(i, kid, outcome, output) do
    command = %{
      schema_version: 1,
      command_id: "resolve-#{outcome}",
      workflow_id: kid,
      step_id: "w",
      outcome: outcome,
      reason: "the worker's host is gone; checked by hand"
    }

    Loom.resolve_step(
      i,
      @context,
      if(output, do: Map.put(command, :output, output), else: command)
    )
  end

  test "a parent whose child run was cancelled can be cancelled", %{i: i, run: run, kid: kid} do
    {:ok, snap} = Loom.get(i, @context, run)

    # The child is still suspended: its effects are not settled.
    assert {:error, %{code: :workflow_not_active}} =
             Loom.cancel(i, @context, Loom.Workflow.cancellation(snap, "early", "operator"))

    assert {:ok, _} = resolve(i, kid, :failed, nil)
    {:ok, child} = Loom.get(i, @context, kid)

    {:ok, _} =
      Loom.cancel(i, @context, Loom.Workflow.cancellation(child, "stop-child", "operator"))

    {:ok, _} = Loom.Testing.await_status(i, @context, kid, :cancelled, timeout: 10_000)

    # The parent's step is still uncertain, but the run it waited on has ended.
    {:ok, snap} = Loom.get(i, @context, run)
    assert step(snap, "c").status == :uncertain
    assert snap.admission_hold.cancellable == true

    assert {:ok, _} =
             Loom.cancel(i, @context, Loom.Workflow.cancellation(snap, "stop", "operator"))

    {:ok, _} = Loom.Testing.await_status(i, @context, run, :cancelled, timeout: 10_000)
  end

  test "a parent whose sibling was cancelled before it started resumes", %{
    i: i,
    run: run,
    kid: kid
  } do
    assert {:ok, _} = resolve(i, kid, :completed, %{"by_hand" => true})
    {:ok, child} = Loom.get(i, @context, kid)
    {:ok, _} = Loom.resume(i, @context, Loom.Workflow.resumption(child, "child-on"))
    {:ok, _} = Loom.Testing.await_status(i, @context, kid, :completed, timeout: 10_000)

    {:ok, snap} = Loom.get(i, @context, run)
    assert snap.continuation.eligible == true
    {:ok, _} = Loom.resume(i, @context, Loom.Workflow.resumption(snap, "go-on"))

    # The sibling never ran, so it runs now; the child's output is joined.
    next = %{workflow_id: run, attempt_id: offered(i, run), claim_id: "next"}
    assert {:ok, _} = Loom.Workers.claim(i, @context, next)
    assert {:ok, _} = Loom.Workers.start(i, @context, next)

    assert {:ok, _} =
             Loom.Workers.complete(
               i,
               @context,
               Map.merge(next, %{outcome: :completed, output: %{"ok" => true}, receipt_ref: "w"})
             )

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert step(done, "r").output == %{"ok" => true}
  end
end
