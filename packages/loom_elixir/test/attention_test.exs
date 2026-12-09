# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.AttentionTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(action, _, resource, %{table: table}) do
      if :ets.member(table, {action, resource[:workflow_id]}), do: :deny, else: :allow
    end
  end

  defmodule Operation do
    def execute(envelope, _) do
      outcome =
        case envelope.input["workflow"]["mode"] do
          "uncertain" -> :uncertain
          "failed" -> :failed
          _ -> :completed
        end

      Loom.Operation.result(envelope, outcome, %{})
    end

    def inspect(envelope, %{owner: owner}), do: observe(:inspect, envelope, owner)
    def cancel(envelope, _, %{owner: owner}), do: observe(:cancel, envelope, owner)

    defp observe(action, envelope, owner) do
      send(owner, {action, self()})

      receive do
        {:outcome, outcome} ->
          Loom.Operation.result(envelope, outcome, %{}, receipt_ref: "verified")
      end
    end
  end

  setup do
    table = :ets.new(:attention_policy, [:public])
    entry = %{module: Operation, options: %{owner: self()}, effect: :read_only}

    i =
      start_supervised!(
        {Loom,
         id: "attention-" <> unique(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{table: table}},
         operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}}
      )

    c = %{
      schema_version: 1,
      scope: %{application: "attention", tenant: "t", resource: "r"},
      actor: %{id: "operator", authority_ref: "grant"}
    }

    %{i: i, c: c, table: table}
  end

  defp unique, do: Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

  defp submit(t, mode \\ "approval") do
    command =
      Loom.Workflow.submission(Loom.Testing.fixture(), unique(), unique(), %{"mode" => mode})

    {:ok, %{workflow_id: id}} = Loom.submit(t.i, t.c, command)

    expected =
      case mode do
        "uncertain" -> :suspended
        "failed" -> :failed
        _ -> :waiting_for_approval
      end

    {:ok, run} = Loom.Testing.await_status(t.i, t.c, id, expected)
    run
  end

  # Test-only archival/legacy fixtures. The coordinator is idle at a gate or
  # suspended; normal lifecycle assertions below use public commands.
  defp metadata(t, id, fun) do
    options = :loom_instance.options(t.i)
    store = :loom_services.store(options)

    :loom_store.transaction(store, fn ->
      {:ok, project} = :loom_store.get(store, :projects, id)
      w = :loom_workflow.metadata(project)
      next = put_elem(project, 5, %{workflow: fun.(w)})
      :ok = :loom_store.commit(store, [{:projects, id, {:ok, project}}], [{:projects, next}], [])
    end)
  end

  test "old runs with fresh gates are discovered once, and replay/resolution stays current", t do
    run = submit(t)
    old = System.system_time(:millisecond) - 120 * 86_400_000
    metadata(t, run.workflow_id, &Map.put(&1, :created_at, old))
    assert {:ok, %{issues: [issue], total_issues: 1}} = Loom.attention(t.i, t.c)
    assert issue.kind == :approval_needed
    assert issue.step_id == "accept" and issue.attempt_id == :null
    assert issue.created_at_unix_ms == old
    assert issue.since_unix_ms > old + 119 * 86_400_000
    assert issue.occurrence == 1
    assert {:ok, %{issues: [same]}} = Loom.attention(t.i, t.c)
    assert same.issue_id == issue.issue_id
    {:ok, current} = Loom.get(t.i, t.c, run.workflow_id)
    {:ok, decision} = Loom.Workflow.decision(current, "accept", "approve", :approve, "receipt")
    assert {:ok, receipt} = Loom.decide_gate(t.i, t.c, decision)
    assert {:ok, ^receipt} = Loom.decide_gate(t.i, t.c, decision)
    {:ok, _} = Loom.Testing.await_status(t.i, t.c, run.workflow_id, :completed)
    assert {:ok, %{issues: [], total_issues: 0}} = Loom.attention(t.i, t.c)
  end

  test "unknown outcomes become exact cleanup issues, then recovery without automatic resumption",
       t do
    run = submit(t, "uncertain")
    assert {:ok, %{issues: [unknown]}} = Loom.attention(t.i, t.c)
    assert unknown.kind == :outcome_unknown and unknown.step_id == "draft"
    assert unknown.attempt_id == hd(hd(run.steps).attempts).attempt_id
    command = Loom.Workflow.effect_cancellation(run, "draft", unknown.attempt_id, "cancel-effect")
    assert {:ok, receipt} = Loom.cancel_effect(t.i, t.c, command)
    assert_receive {:cancel, worker}, 5000
    assert {:ok, %{issues: [cleanup], counts: counts}} = Loom.attention(t.i, t.c)
    assert cleanup.kind == :cleanup_unconfirmed and cleanup.attempt_id == unknown.attempt_id
    assert counts.outcome_unknown == 0 and counts.cleanup_unconfirmed == 1
    assert is_integer(cleanup.since_unix_ms)
    assert {:ok, ^receipt} = Loom.cancel_effect(t.i, t.c, command)
    assert {:ok, %{issues: [same]}} = Loom.attention(t.i, t.c)
    assert same.issue_id == cleanup.issue_id
    send(worker, {:outcome, :cancelled})
    page = await_kind(t, :recovery_required)
    assert hd(page.issues).attempt_id == :null
    assert is_integer(hd(page.issues).since_unix_ms)
    assert {:ok, %{status: :suspended}} = Loom.get(t.i, t.c, run.workflow_id)
  end

  test "safe retry evidence gets a recovery issue bound to the exact attempt", t do
    run = submit(t, "uncertain")
    attempt = hd(hd(run.steps).attempts).attempt_id
    cmd = Loom.Workflow.reconciliation(run, "draft", attempt, "inspect")
    {:ok, _} = Loom.reconcile(t.i, t.c, cmd)
    assert_receive {:inspect, worker}, 5000

    assert {:ok, %{issues: [%{kind: :outcome_unknown, reconciliation_status: :checking}]}} =
             Loom.attention(t.i, t.c)

    send(worker, {:outcome, :safely_retryable})
    page = await_kind(t, :recovery_required)
    assert hd(page.issues).attempt_id == attempt
  end

  test "authorization applies to counts, cursors, polls and scope before returning rows", t do
    a = submit(t)
    b = submit(t)

    assert {:ok, %{issues: [_], has_more: true, next_cursor: cursor}} =
             Loom.attention(t.i, t.c, limit: 1)

    :ets.insert(t.table, {{:read, a.workflow_id}, true})

    assert {:ok, %{issues: [only], total_issues: 1, counts: %{approval_needed: 1}}} =
             Loom.attention(t.i, t.c)

    assert only.workflow_id == b.workflow_id
    assert {:ok, next} = Loom.attention(t.i, t.c, cursor: cursor)
    refute Enum.any?(next.issues, &(&1.workflow_id == a.workflow_id))
    other = put_in(t.c, [:scope, :tenant], "other")
    assert {:ok, %{issues: [], total_issues: 0}} = Loom.attention(t.i, other)
    assert {:error, %{code: :invalid_cursor}} = Loom.attention(t.i, other, cursor: cursor)

    assert {:error, %{code: :invalid_cursor}} =
             Loom.attention(t.i, t.c, cursor: cursor, kind: :recovery_required)

    :ets.insert(t.table, {{:list, nil}, true})
    assert {:error, %{code: :forbidden}} = Loom.attention(t.i, t.c)
  end

  test "keyset pages do not duplicate issues after earlier resolutions; bounds never truncate",
       t do
    runs = for _ <- 1..3, do: submit(t)
    assert {:ok, first} = Loom.attention(t.i, t.c, limit: 1)
    assert {:ok, second} = Loom.attention(t.i, t.c, limit: 1, cursor: first.next_cursor)
    assert hd(first.issues).issue_id != hd(second.issues).issue_id
    run = Enum.find(runs, &(&1.workflow_id == hd(first.issues).workflow_id))
    {:ok, decision} = Loom.Workflow.decision(run, "accept", "approve-first", :approve, "receipt")
    {:ok, _} = Loom.decide_gate(t.i, t.c, decision)
    {:ok, _} = Loom.Testing.await_status(t.i, t.c, run.workflow_id, :completed)
    assert {:ok, again} = Loom.attention(t.i, t.c, limit: 1, cursor: first.next_cursor)
    assert hd(again.issues).issue_id == hd(second.issues).issue_id
    assert {:error, %{code: :query_limit_exceeded}} = Loom.attention(t.i, t.c, scan_limit: 1)

    assert {:error, %{code: :query_limit_exceeded}} =
             Loom.attention(t.i, t.c, attempt_scan_limit: 1)

    for options <- [[limit: 0], [scan_limit: 10_001], [kind: :unknown_kind]] do
      assert {:error, %{code: :invalid_input}} = Loom.attention(t.i, t.c, options)
    end
  end

  test "terminal history does not consume discovery bound and legacy issue age stays unknown",
       t do
    for _ <- 1..5, do: submit(t, "failed")
    run = submit(t)
    metadata(t, run.workflow_id, &Map.drop(&1, [:approval_waits, :approval_timing_version]))
    assert {:ok, %{issues: [issue]}} = Loom.attention(t.i, t.c, scan_limit: 1)
    assert issue.since_unix_ms == :null and issue.occurrence == :null
  end

  defp await_kind(t, kind, remaining \\ 100) do
    {:ok, page} = Loom.attention(t.i, t.c)

    if Enum.map(page.issues, & &1.kind) == [kind] do
      page
    else
      assert remaining > 0, "attention did not reach #{kind}: #{inspect(page)}"
      Process.sleep(10)
      await_kind(t, kind, remaining - 1)
    end
  end
end
