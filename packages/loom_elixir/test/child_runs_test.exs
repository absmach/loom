# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.ChildRunsTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(action, _, resource, %{table: table}) do
      if :ets.member(table, {action, resource[:workflow_id]}), do: :deny, else: :allow
    end
  end

  defmodule Redactor do
    def redact(record, _), do: {:ok, record}
  end

  defmodule Operation do
    def execute(envelope, %{owner: owner} = options) do
      if envelope.operation == "fixture.draft" do
        send(owner, {:worker, envelope.workflow_id, self(), envelope.attempt_id, options})
        wait(options)
      end

      Loom.Operation.result(envelope, :completed, %{})
    end

    defp wait(options) do
      receive do
        {:call, from, fun} ->
          send(from, {:result, fun.(options)})
          wait(options)

        :finish ->
          :ok
      end
    end
  end

  setup do
    table = :ets.new(:child_policy, [:public])
    entry = %{module: Operation, options: %{owner: self()}, effect: :read_only}

    instance =
      start_supervised!(
        {Loom,
         id: "child-runs-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{table: table}},
         activity: %{module: Redactor, options: %{}},
         operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}}
      )

    context = %{
      schema_version: 1,
      scope: %{application: "child-test", tenant: "t", resource: "r"},
      actor: %{id: "operator", authority_ref: "grant"}
    }

    {:ok, %{workflow_id: id}} = Loom.submit(instance, context, command(:waiting))
    assert_receive {:worker, ^id, worker, attempt, options}, 5000

    %{
      i: instance,
      c: context,
      id: id,
      worker: worker,
      attempt: attempt,
      options: options,
      table: table,
      parent: %{workflow_id: id, step_id: "draft", attempt_id: attempt}
    }
  end

  defp command(mode \\ :complete) do
    definition = Loom.Testing.fixture()
    step = hd(definition.steps)
    step = if mode == :waiting, do: step, else: %{step | operation: "fixture.review"}
    definition = %{definition | steps: [step], name: "Declared child"}
    id = "child-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    Loom.Workflow.submission(definition, id, id, %{})
  end

  defp children(t, opts \\ []), do: Loom.child_runs(t.i, t.c, t.id, "draft", t.attempt, opts)

  # Some calls write many records; leave room for a busy durable store.
  defp call(t, fun) do
    send(t.worker, {:call, self(), fun})
    assert_receive {:result, value}, 15_000
    value
  end

  test "atomic declared lineage, replay, nested run and exact span backlink", t do
    {:ok, span} = call(t, &Loom.Span.start(&1, :tool, "delegate"))
    parent = Map.put(t.parent, :span_id, Loom.Span.id(span))
    cmd = command(:waiting)
    assert {:ok, %{workflow_id: child}} = Loom.submit_child(t.i, t.c, cmd, parent)
    assert_receive {:worker, ^child, child_worker, child_attempt, _}, 5000
    assert {:ok, %{workflow_id: ^child}} = Loom.submit_child(t.i, t.c, cmd, parent)
    assert {:error, %{code: :idempotency_conflict}} = Loom.submit_child(t.i, t.c, cmd, t.parent)
    assert {:ok, %{child_runs: [row], total_child_runs: 1}} = children(t)
    assert row.workflow_id == child and row.parent_span_id == Loom.Span.id(span)
    assert row.status == :running
    assert {:ok, %{parent_run: backlink}} = Loom.get(t.i, t.c, child)
    assert Map.take(backlink, Map.keys(parent)) == parent
    grandparent = %{workflow_id: child, step_id: "draft", attempt_id: child_attempt}
    assert {:ok, %{workflow_id: grandchild}} = Loom.submit_child(t.i, t.c, command(), grandparent)
    assert {:ok, %{parent_run: %{workflow_id: ^child}}} = Loom.get(t.i, t.c, grandchild)

    assert {:ok, %{child_runs: [%{workflow_id: ^grandchild}]}} =
             Loom.child_runs(t.i, t.c, child, "draft", child_attempt)

    # Log capture and final span writes must preserve the independent child index.
    call(t, fn opts ->
      for _ <- 1..70,
          do:
            Loom.Activity.emit(opts, %{schema_version: 1, kind: :log, level: :info, text: "noise"})

      Loom.Span.finish(opts, span)
    end)

    send(t.worker, :finish)
    {:ok, _} = Loom.Testing.await_status(t.i, t.c, t.id, :completed)
    assert {:ok, %{workflow_id: ^child}} = Loom.submit_child(t.i, t.c, cmd, parent)
    assert {:error, %{code: :invalid_parent_run}} = Loom.submit_child(t.i, t.c, command(), parent)
    assert {:ok, %{child_runs: [%{workflow_id: ^child}]}} = children(t)
    send(child_worker, :finish)
  end

  test "invalid references never create a child; scope and target authority are checked", t do
    for parent <- [
          %{t.parent | step_id: "review"},
          %{t.parent | attempt_id: "absent"},
          Map.put(t.parent, :span_id, "absent")
        ] do
      assert {:error, %{code: :invalid_parent_run}} =
               Loom.submit_child(t.i, t.c, command(), parent)
    end

    assert {:ok, %{total_child_runs: 0}} = children(t)
    other = put_in(t.c, [:scope, :tenant], "other")
    assert {:error, %{code: :not_found}} = Loom.submit_child(t.i, other, command(), t.parent)
    :ets.insert(t.table, {{:read, t.id}, true})
    assert {:error, %{code: :forbidden}} = Loom.submit_child(t.i, t.c, command(), t.parent)
    :ets.delete(t.table, {:read, t.id})
    assert {:ok, %{workflow_id: child}} = Loom.submit_child(t.i, t.c, command(), t.parent)
    :ets.insert(t.table, {{:read, child}, true})

    assert {:ok, %{child_runs: [%{ordinal: 1, availability: :unavailable} = withheld]}} =
             children(t)

    assert map_size(withheld) == 2
    :ets.delete(t.table, {:read, child})
    :ets.insert(t.table, {{:read, t.id}, true})

    assert {:ok, %{parent_run: %{availability: :unavailable} = hidden}} =
             Loom.get(t.i, t.c, child)

    assert map_size(hidden) == 1
    assert {:error, %{code: :forbidden}} = children(t)
  end

  test "bounded pagination, strict inputs, and cancellation remain independent", t do
    {:ok, %{workflow_id: child}} = Loom.submit_child(t.i, t.c, command(:waiting), t.parent)
    assert_receive {:worker, ^child, _, _, _}, 5000
    {:ok, %{workflow_id: second}} = Loom.submit_child(t.i, t.c, command(), t.parent)

    assert {:ok, %{child_runs: [%{workflow_id: ^child}], has_more: true, next_cursor: 1}} =
             children(t, limit: 1)

    assert {:ok, %{child_runs: [%{workflow_id: ^second}], has_more: false}} =
             children(t, after_sequence: 1)

    assert {:ok, %{cursor_ahead: true, child_runs: []}} = children(t, after_sequence: 3)

    for options <- [[limit: 65], [after_sequence: -1], [unknown: true]],
        do: assert({:error, %{code: :invalid_input}} = children(t, options))

    assert {:error, %{code: :not_found}} = Loom.child_runs(t.i, t.c, t.id, "wrong", t.attempt)
    {:ok, run} = Loom.get(t.i, t.c, t.id)

    {:ok, _} =
      Loom.cancel(t.i, t.c, %{
        schema_version: 1,
        workflow_id: t.id,
        command_id: "cancel-parent",
        expected_revision: run.revision,
        reason: "Test independence"
      })

    {:ok, _} = Loom.Testing.await_status(t.i, t.c, t.id, :cancelled)

    assert {:ok, %{status: :running, parent_run: %{workflow_id: parent_id}}} =
             Loom.get(t.i, t.c, child)

    assert parent_id == t.id
    assert {:ok, %{child_runs: [%{status: :running} | _]}} = children(t)
  end

  test "parent transition after preflight rolls back the entire child submission", t do
    options = :loom_instance.options(t.i)
    cmd = Map.put(command(), :parent_run, t.parent)
    project = :loom_workflow.build(options, t.c, cmd)
    assert :ok = :loom_child_runs.authorize(options, t.c, project)
    send(t.worker, :finish)
    {:ok, _} = Loom.Testing.await_status(t.i, t.c, t.id, :completed)
    assert catch_error(:loom_workflow.save(project, %{}, options, :workflow_submitted, %{}, []))
    child_id = :loom_workflow.id(options.instance_id, t.c.scope, cmd.command_id)

    assert {:error, :not_found} =
             :loom_store.get(:loom_services.store(options), :projects, child_id)

    assert {:ok, %{total_child_runs: 0}} = children(t)
  end

  @tag timeout: 120_000
  test "64 children survive and overflow is rejected without evicting or creating", t do
    for _ <- 1..64 do
      assert {:ok, %{workflow_id: child}} = Loom.submit_child(t.i, t.c, command(), t.parent)
      {:ok, _} = Loom.Testing.await_status(t.i, t.c, child, :completed)
    end

    assert {:error, %{code: :child_run_limit_reached}} =
             Loom.submit_child(t.i, t.c, command(), t.parent)

    assert {:ok, %{total_child_runs: 64, has_more: false, child_runs: rows}} = children(t)
    assert Enum.map(rows, & &1.ordinal) == Enum.to_list(1..64)
  end
end
