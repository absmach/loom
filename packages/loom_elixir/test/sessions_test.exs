# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.SessionsTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(action, _, resource, %{table: table}) do
      if :ets.member(table, action) or :ets.member(table, {action, resource[:workflow_id]}),
        do: :deny,
        else: :allow
    end
  end

  defmodule Operation do
    def execute(envelope, %{owner: owner}) do
      if envelope.input["workflow"]["pause"] do
        send(owner, {:session_worker, envelope.workflow_id, envelope.attempt_id, self()})

        receive do
          :finish -> :ok
        end
      end

      Loom.Operation.result(envelope, :completed, %{})
    end
  end

  setup do
    table = :ets.new(:session_policy, [:public])

    options = [
      id: "sessions-" <> unique(),
      storage: Loom.PostgresTestStorage.storage(),
      authorization: %{module: Policy, options: %{table: table}},
      operations: %{
        {"fixture.draft", "1"} => %{
          module: Operation,
          options: %{owner: self()},
          effect: :read_only
        }
      }
    ]

    i = start_supervised!({Loom, options})

    c = %{
      schema_version: 1,
      scope: %{application: "app", tenant: "tenant", resource: "workspace"},
      actor: %{id: "operator", authority_ref: "host-grant"}
    }

    %{i: i, c: c, table: table, options: options}
  end

  defp unique, do: Base.encode16(:crypto.strong_rand_bytes(10), case: :lower)
  defp session(id \\ "conversation"), do: %{namespace: "support", id: id}

  defp command(correlation) do
    d = Loom.Testing.fixture()
    d = %{d | steps: [hd(d.steps)]}
    cmd = Loom.Workflow.submission(d, unique(), unique(), %{})
    if correlation, do: Map.put(cmd, :session, correlation), else: cmd
  end

  defp submit(t, correlation, context \\ nil) do
    {:ok, %{workflow_id: id}} = Loom.submit(t.i, context || t.c, command(correlation))
    {:ok, run} = Loom.Testing.await_status(t.i, context || t.c, id, :completed)
    run
  end

  test "membership is explicit, host-authorized, immutable and included in idempotency", t do
    cmd = command(session())
    :ets.insert(t.table, {:correlate_session, true})
    assert {:error, %{code: :forbidden}} = Loom.submit(t.i, t.c, cmd)
    assert {:ok, %{sessions: [], total_runs: 0}} = Loom.sessions(t.i, t.c)
    :ets.delete(t.table, :correlate_session)
    assert {:ok, result} = Loom.submit(t.i, t.c, cmd)
    assert {:ok, ^result} = Loom.submit(t.i, t.c, cmd)

    assert {:error, %{code: :idempotency_conflict}} =
             Loom.submit(t.i, t.c, %{cmd | session: session("other")})

    :ets.insert(t.table, {:correlate_session, true})
    assert {:error, %{code: :forbidden}} = Loom.submit(t.i, t.c, cmd)
    plain = submit(t, nil)
    assert plain.session == :null
    :ets.delete(t.table, :correlate_session)

    assert {:error, %{code: :invalid_input}} =
             Loom.submit(t.i, t.c, %{cmd | session: %{id: "untrusted"}})

    assert {:error, %{code: :invalid_input}} =
             Loom.submit(t.i, t.c, %{cmd | session: %{namespace: "n", id: ""}})
  end

  test "namespace, application, tenant, resource and instance are separate identities", t do
    a = submit(t, session())
    b = submit(t, %{namespace: "sales", id: "conversation"})

    for {key, value} <- [application: "other", tenant: "other", resource: "other"] do
      foreign = %{t.c | scope: Map.put(t.c.scope, key, value)}
      submit(t, session(), foreign)
      assert {:ok, %{total_runs: 1}} = Loom.sessions(t.i, foreign)
    end

    submit(t, nil)
    assert {:ok, %{total_sessions: 2, total_runs: 2}} = Loom.sessions(t.i, t.c)
    assert {:ok, %{workflows: [row]}} = Loom.sessions(t.i, t.c, session: session())
    assert row.workflow_id == a.workflow_id
    refute row.workflow_id == b.workflow_id
    other = start_supervised!({Loom, Keyword.put(t.options, :id, unique())})
    assert {:ok, %{sessions: []}} = Loom.sessions(other, t.c)
  end

  test "bounded pages contain each readable run once; cursor binds caller and membership", t do
    ids = for _ <- 1..3, do: submit(t, session()).workflow_id
    submit(t, session("other"))
    assert {:ok, p1} = Loom.sessions(t.i, t.c, session: session(), limit: 2)
    assert p1.total_runs == 3 and p1.has_more

    assert {:ok, p2} =
             Loom.sessions(t.i, t.c, session: session(), limit: 2, cursor: p1.next_cursor)

    assert Enum.sort(Enum.map(p1.workflows ++ p2.workflows, & &1.workflow_id)) == Enum.sort(ids)
    refute p2.has_more
    assert p2.session.run_count == 3
    assert p2.session.counts == %{completed: 3}
    refute Map.has_key?(p2.session, :usage)
    refute Map.has_key?(p2.session, :duration_ms)

    assert {:error, %{code: :stale_cursor}} =
             Loom.sessions(t.i, t.c, session: session("other"), cursor: p1.next_cursor)

    c = put_in(t.c, [:actor, :id], "another")

    assert {:error, %{code: :stale_cursor}} =
             Loom.sessions(t.i, c, session: session(), cursor: p1.next_cursor)

    submit(t, session())

    assert {:error, %{code: :stale_cursor}} =
             Loom.sessions(t.i, t.c, session: session(), cursor: p1.next_cursor)

    assert {:error, %{code: :query_limit_exceeded}} = Loom.sessions(t.i, t.c, scan_limit: 1)
    assert {:error, %{code: :stale_cursor}} = Loom.sessions(t.i, t.c, cursor: "invalid")
    assert {:error, %{code: :invalid_input}} = Loom.sessions(t.i, t.c, limit: 101)
  end

  test "read revocation removes runs, labels and counts and invalidates prior pages", t do
    a = submit(t, session())
    b = submit(t, session())
    assert {:ok, page} = Loom.sessions(t.i, t.c, session: session(), limit: 1)
    :ets.insert(t.table, {{:read, a.workflow_id}, true})

    assert {:error, %{code: :stale_cursor}} =
             Loom.sessions(t.i, t.c, session: session(), cursor: page.next_cursor)

    assert {:ok, %{workflows: [row], total_runs: 1}} = Loom.sessions(t.i, t.c, session: session())
    assert row.workflow_id == b.workflow_id
    :ets.insert(t.table, {{:read, b.workflow_id}, true})
    assert {:ok, %{sessions: [], total_runs: 0}} = Loom.sessions(t.i, t.c)
    assert {:error, %{code: :not_found}} = Loom.sessions(t.i, t.c, session: session())
    :ets.insert(t.table, {:list, true})
    assert {:error, %{code: :forbidden}} = Loom.sessions(t.i, t.c)
  end

  test "session catalog paging exposes only visible distinct namespaces and IDs", t do
    for n <- 1..3, do: submit(t, session(to_string(n)))
    assert {:ok, a} = Loom.sessions(t.i, t.c, limit: 2)
    assert {:ok, b} = Loom.sessions(t.i, t.c, limit: 2, cursor: a.next_cursor)
    assert a.total_sessions == 3
    assert Enum.sort(Enum.map(a.sessions ++ b.sessions, & &1.id)) == ~w(1 2 3)
  end

  test "child lineage does not infer session membership or duplicate explicitly linked runs", t do
    cmd = %{command(session()) | input: %{"pause" => true}}
    {:ok, %{workflow_id: parent}} = Loom.submit(t.i, t.c, cmd)
    assert_receive {:session_worker, ^parent, attempt, worker}, 5000
    ref = %{workflow_id: parent, step_id: "draft", attempt_id: attempt}
    {:ok, %{workflow_id: plain}} = Loom.submit_child(t.i, t.c, command(nil), ref)
    {:ok, plain_run} = Loom.Testing.await_status(t.i, t.c, plain, :completed)
    assert plain_run.session == :null
    {:ok, %{workflow_id: linked}} = Loom.submit_child(t.i, t.c, command(session()), ref)
    {:ok, _} = Loom.Testing.await_status(t.i, t.c, linked, :completed)
    assert {:ok, %{total_runs: 2, workflows: rows}} = Loom.sessions(t.i, t.c, session: session())
    assert Enum.sort(Enum.map(rows, & &1.workflow_id)) == Enum.sort([parent, linked])
    send(worker, :finish)
    {:ok, _} = Loom.Testing.await_status(t.i, t.c, parent, :completed)
  end

  @tag skip: System.get_env("LOOM_PG_ENGINE_TEST") != "1"
  test "PostgreSQL restart preserves session identity and pagination without backfilling legacy runs",
       t do
    a = submit(t, session())
    submit(t, session())
    submit(t, nil)
    assert {:ok, page} = Loom.sessions(t.i, t.c, session: session(), limit: 1)
    stop_supervised!({Loom.Instance, t.options[:id]})
    next = start_supervised!({Loom, t.options})
    assert {:ok, run} = Loom.get(next, t.c, a.workflow_id)
    assert run.session == session()

    assert {:ok, %{total_runs: 2, workflows: [_]}} =
             Loom.sessions(next, t.c, session: session(), limit: 1, cursor: page.next_cursor)
  end
end
