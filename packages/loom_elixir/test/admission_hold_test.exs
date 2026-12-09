# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.AdmissionHoldTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(action, _, resource, %{table: t}) do
      if :ets.member(t, {action, resource[:workflow_id]}), do: :deny, else: :allow
    end
  end

  defmodule Operation do
    def execute(e, %{owner: owner}) do
      send(owner, {:executed, e.workflow_id, e.attempt_id})
      if e.input["workflow"]["block"], do: receive(do: (:release -> :ok))
      Loom.Operation.result(e, :completed, %{}, usage_microunits: 1, receipt_ref: "verified")
    end
  end

  setup do
    table = :ets.new(:hold_policy, [:public])

    c = %{
      schema_version: 1,
      scope: %{application: "hold", tenant: "t", resource: "r"},
      actor: %{id: "operator", authority_ref: "grant"}
    }

    %{table: table, c: c}
  end

  defp unique, do: Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

  defp start(t, extra) do
    id = "hold-" <> unique()

    entry = %{
      module: Operation,
      options: %{owner: self()},
      effect: :read_only,
      reserve_microunits: 5
    }

    opts =
      Keyword.merge(
        [
          id: id,
          storage: Loom.PostgresTestStorage.storage(),
          authorization: %{module: Policy, options: %{table: t.table}},
          operations: %{{"fixture.draft", "1"} => entry}
        ],
        extra
      )

    {start_supervised!({Loom, opts}), opts}
  end

  defp submit(i, t, policy \\ :suspend, local_budget \\ 100) do
    d = Loom.Testing.fixture()

    d = %{
      d
      | steps: [hd(d.steps)],
        limits: %{d.limits | max_attempts: 4, max_cost_microunits: local_budget}
    }

    d = if policy == :legacy, do: d, else: Map.put(d, :admission_policy, policy)
    command = Loom.Workflow.submission(d, unique(), unique(), %{})
    {:ok, %{workflow_id: id}} = Loom.submit(i, t.c, command)
    {id, command}
  end

  defp await(i, t, id, status), do: Loom.Testing.await_status(i, t.c, id, status)

  defp limit(i, t, kind, value) do
    {query, change, key} =
      case kind do
        :capacity ->
          {&Loom.outstanding_capacity/2, &Loom.set_outstanding_capacity/3, :max_outstanding}

        :budget ->
          {&Loom.budget/2, &Loom.set_budget/3, :budget_microunits}
      end

    {:ok, current} = query.(i, t.c)

    change.(
      i,
      t.c,
      Map.put(
        %{
          schema_version: 1,
          command_id: unique(),
          expected_revision: current.revision,
          reason: "Hold lifecycle test"
        },
        key,
        value
      )
    )
  end

  test "capacity hold persists until authorized resume, rechecks current limits, and dispatches once",
       t do
    {i, _} = start(t, capacity: %{max_outstanding: 0})
    {id, command} = submit(i, t)
    {:ok, run} = await(i, t, id, :suspended)
    assert run.admission_hold.cancellable
    assert run.continuation.reason == :outstanding_limit_reached
    [hold] = run.admission_hold.holds
    assert hold.kind == :capacity_blocked
    assert {:ok, %{issues: [issue]}} = Loom.attention(i, t.c, kind: :capacity_blocked)
    assert issue.attempt_id == hold.attempt_id and issue.since_unix_ms == hold.since_unix_ms
    refute_receive {:executed, ^id, _}, 30

    assert {:error, %{code: :outstanding_limit_reached}} =
             Loom.resume(i, t.c, Loom.Workflow.resumption(run, "still-full"))

    assert {:ok, %{workflow_id: ^id}} = Loom.submit(i, t.c, command)
    {:ok, _} = limit(i, t, :capacity, 1)
    {:ok, ready} = Loom.get(i, t.c, id)
    assert ready.status == :suspended and ready.continuation.eligible
    assert {:ok, %{issues: [%{issue_id: same, current_reason: :ready}]}} = Loom.attention(i, t.c)
    assert same == issue.issue_id
    refute_receive {:executed, ^id, _}, 30
    # A limit changed after review must reject without consuming another attempt.
    {:ok, _} = limit(i, t, :capacity, 0)

    assert {:error, %{code: :outstanding_limit_reached}} =
             Loom.resume(i, t.c, Loom.Workflow.resumption(ready, "changed-limit"))

    {:ok, blocked} = Loom.get(i, t.c, id)
    assert hd(blocked.steps).attempt_count == 1
    {:ok, _} = limit(i, t, :capacity, 1)
    cmd = Loom.Workflow.resumption(ready, "resume-hold")
    :ets.insert(t.table, {{:resume, id}, true})
    assert {:error, %{code: :forbidden}} = Loom.resume(i, t.c, cmd)
    :ets.delete(t.table, {:resume, id})
    assert {:ok, receipt} = Loom.resume(i, t.c, cmd)
    assert {:ok, ^receipt} = Loom.resume(i, t.c, cmd)
    {:ok, done} = await(i, t, id, :completed)
    assert done.admission_hold.holds == []
    assert {:ok, %{issues: []}} = Loom.attention(i, t.c)
    assert_receive {:executed, ^id, new_attempt}
    assert new_attempt != hold.attempt_id
    refute_receive {:executed, ^id, _}, 30
  end

  test "budget holds distinguish instance and immutable workflow limits", t do
    for {limit0, local, reason} <- [
          {0, 100, :instance_budget_exhausted},
          {100, 0, :workflow_budget_exhausted}
        ] do
      {i, _} = start(t, budget_microunits: limit0)
      {id, _} = submit(i, t, :suspend, local)
      {:ok, run} = await(i, t, id, :suspended)

      assert {:ok, %{issues: [%{kind: :budget_blocked, admission_reason: ^reason}]}} =
               Loom.attention(i, t.c)

      assert run.continuation.reason == reason
      {:ok, _} = limit(i, t, :budget, 1000)
      {:ok, ready} = Loom.get(i, t.c, id)

      if reason == :instance_budget_exhausted do
        assert ready.continuation.eligible
        {:ok, _} = Loom.resume(i, t.c, Loom.Workflow.resumption(ready, "resume-budget"))
        {:ok, _} = await(i, t, id, :completed)
      else
        assert ready.continuation.reason == :workflow_budget_exhausted

        cmd =
          Loom.Workflow.cancellation(
            ready,
            "cancel-fixed-budget",
            "Submit a separately reviewed workflow"
          )

        assert {:ok, receipt} = Loom.cancel(i, t.c, cmd)
        assert {:ok, ^receipt} = Loom.cancel(i, t.c, cmd)
        {:ok, cancelled} = await(i, t, id, :cancelled)
        assert cancelled.admission_hold.holds == []
        refute_receive {:executed, ^id, _}, 30
      end

      assert {:ok, %{issues: []}} = Loom.attention(i, t.c)
    end
  end

  test "lifting the budget altogether frees a run it held", t do
    {i, _} = start(t, budget_microunits: 4)
    {id, _} = submit(i, t)
    {:ok, _} = await(i, t, id, :suspended)
    {:ok, _} = limit(i, t, :budget, :null)
    {:ok, run} = Loom.get(i, t.c, id)
    assert run.continuation.eligible
    {:ok, _} = Loom.resume(i, t.c, Loom.Workflow.resumption(run, "lifted"))
    {:ok, _} = await(i, t, id, :completed)
  end

  @tag skip: System.get_env("LOOM_PG_ENGINE_TEST") != "1"
  test "a restart after the first budget was set keeps active runs going", t do
    {i, opts} = start(t, [])

    d =
      Loom.Workflow.new("waits",
        definition_version: "1",
        policy_version: "1",
        limits: Loom.Testing.fixture().limits
      )
      |> Loom.Workflow.wait("hold", "go", 60_000)

    {:ok, %{workflow_id: id}} =
      Loom.submit(i, t.c, Loom.Workflow.submission(d, unique(), unique(), %{}))

    {:ok, %{status: status}} = Loom.get(i, t.c, id)
    {:ok, _} = limit(i, t, :budget, 100)
    stop_supervised!({Loom.Instance, opts[:id]})
    next = start_supervised!({Loom, opts})

    assert Enum.any?(1..200, fn _ ->
             {:ok, %{events: events}} = Loom.events(next, t.c, id, limit: 100)
             Enum.any?(events, &(&1.type == "workflow_recovered")) or (Process.sleep(10) && false)
           end)

    {:ok, run} = Loom.get(next, t.c, id)
    assert run.status == status

    {:ok, _} =
      Loom.signal(next, t.c, %{
        schema_version: 1,
        command_id: unique(),
        workflow_id: id,
        expected_revision: run.revision,
        step_id: "hold",
        signal_name: "go",
        value: %{}
      })

    {:ok, _} = await(next, t, id, :completed)
  end

  test "cancellation checks authority and revision and clears exact holds without dispatch", t do
    {i, _} = start(t, capacity: %{max_outstanding: 0})
    {id, _} = submit(i, t)
    {:ok, run} = await(i, t, id, :suspended)
    cmd = Loom.Workflow.cancellation(run, "cancel-hold", "No longer needed")

    assert {:error, %{code: :stale_revision}} =
             Loom.cancel(i, t.c, %{cmd | expected_revision: run.revision - 1})

    :ets.insert(t.table, {{:cancel, id}, true})
    assert {:error, %{code: :forbidden}} = Loom.cancel(i, t.c, cmd)
    :ets.delete(t.table, {:cancel, id})
    assert {:ok, _} = Loom.cancel(i, t.c, cmd)
    assert {:ok, %{status: :cancelled}} = Loom.get(i, t.c, id)
    assert {:ok, %{issues: [], total_issues: 0}} = Loom.attention(i, t.c)
    refute_receive {:executed, ^id, _}, 30
  end

  test "legacy and explicit fail policies retain terminal denial; holds isolate scopes and paginate",
       t do
    {i, _} = start(t, capacity: %{max_outstanding: 0})

    for policy <- [:legacy, :fail] do
      {id, _} = submit(i, t, policy)
      {:ok, _} = await(i, t, id, :failed)
    end

    assert {:ok, %{total_issues: 0}} = Loom.attention(i, t.c)

    for _ <- 1..3 do
      {id, _} = submit(i, t)
      {:ok, _} = await(i, t, id, :suspended)
    end

    assert {:ok, first} = Loom.attention(i, t.c, kind: :capacity_blocked, limit: 1)
    assert first.total_issues == 3 and first.has_more

    assert {:ok, second} =
             Loom.attention(i, t.c, kind: :capacity_blocked, limit: 1, cursor: first.next_cursor)

    assert hd(first.issues).issue_id != hd(second.issues).issue_id
    :ets.insert(t.table, {{:read, hd(first.issues).workflow_id}, true})
    assert {:ok, %{total_issues: 2, counts: %{capacity_blocked: 2}}} = Loom.attention(i, t.c)
    other = put_in(t.c, [:scope, :resource], "other")
    assert {:ok, %{total_issues: 0}} = Loom.attention(i, other)
  end

  test "a hold cannot conceal or cancel unresolved parallel side effects", t do
    entry = %{module: Operation, options: %{owner: self()}, effect: :uncertain_mutation}

    {i, _} =
      start(t, capacity: %{max_outstanding: 1}, operations: %{{"fixture.draft", "1"} => entry})

    d = Loom.Testing.fixture()
    a = hd(d.steps)

    d =
      %{d | steps: [a, %{a | id: "parallel"}], limits: %{d.limits | max_attempts: 4}}
      |> Map.put(:admission_policy, :suspend)

    id = unique()

    {:ok, %{workflow_id: id}} =
      Loom.submit(i, t.c, Loom.Workflow.submission(d, id, id, %{"block" => true}))

    {:ok, run} = await(i, t, id, :suspended)
    assert length(run.admission_hold.holds) == 1
    refute run.admission_hold.cancellable
    assert {:ok, %{issues: issues}} = Loom.attention(i, t.c)
    assert Enum.sort(Enum.map(issues, & &1.kind)) == [:capacity_blocked, :outcome_unknown]

    assert {:error, %{code: :workflow_not_active}} =
             Loom.cancel(
               i,
               t.c,
               Loom.Workflow.cancellation(run, "unsafe-cancel", "Do not hide external work")
             )

    {:ok, _} = limit(i, t, :capacity, 10)
    {:ok, current} = Loom.get(i, t.c, id)
    refute current.continuation.eligible
    assert {:error, _} = Loom.resume(i, t.c, Loom.Workflow.resumption(current, "unsafe-resume"))
  end

  @tag skip: System.get_env("LOOM_PG_ENGINE_TEST") != "1"
  test "holds and identity survive instance restart; limits do not replay work", t do
    if match?({:postgres, _}, Loom.PostgresTestStorage.storage()) do
      {i, opts} = start(t, capacity: %{max_outstanding: 0})
      {id, _} = submit(i, t)
      {:ok, _} = await(i, t, id, :suspended)
      {:ok, %{issues: [before]}} = Loom.attention(i, t.c)
      stop_supervised!({Loom.Instance, opts[:id]})
      next = start_supervised!({Loom, opts})
      {:ok, run} = await(next, t, id, :suspended)
      {:ok, %{issues: [after_restart]}} = Loom.attention(next, t.c)

      assert after_restart.issue_id == before.issue_id and
               after_restart.since_unix_ms == before.since_unix_ms

      assert run.admission_hold.cancellable
      {:ok, _} = limit(next, t, :capacity, 1)
      refute_receive {:executed, ^id, _}, 30
      {:ok, _} = Loom.resume(next, t.c, Loom.Workflow.resumption(run, "after-restart"))
      {:ok, _} = await(next, t, id, :completed)
    end
  end
end
