# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomBulkSelectTest do
  # Bulk actions on the runs a search selects: a preview, bounded batches whose
  # targets are fixed when first accepted, and the ordinary per-run command for
  # each item.
  use ExUnit.Case, async: false

  # Denies `{action, workflow_id}` pairs the test inserts.
  defmodule Policy do
    def authorize(action, _, resource, %{table: t}) do
      id = if is_map(resource), do: Map.get(resource, :workflow_id)
      if :ets.member(t, {action, id}), do: :deny, else: :allow
    end
  end

  # Fails while the test's "broken" flag is set, for steps named "second".
  defmodule Work do
    def execute(envelope, _) do
      if envelope.input["step"]["name"] == "second" and
           :persistent_term.get(:loom_bulk_broken, false),
         do: Loom.Operation.result(envelope, :failed, %{"reason" => "bug"}, retryable: false),
         else: Loom.Operation.result(envelope, :completed, %{}, receipt_ref: "r")
    end
  end

  @limits %{
    max_steps: 8,
    max_attempts: 3,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  # Each test has its own scope: on PostgreSQL every instance shares one database.
  setup do
    table = :ets.new(:bulk_policy, [:public])

    ctx = %{
      schema_version: 1,
      scope: %{application: "sdk", tenant: "t", resource: Loom.PostgresTestStorage.id()},
      actor: %{id: "operator", authority_ref: "grant"}
    }

    %{table: table, ctx: ctx, i: start(table, :loom, [])}
  end

  defp start(table, id, extra, entry \\ %{}) do
    opts =
      [
        id: Loom.PostgresTestStorage.id(),
        storage: Loom.PostgresTestStorage.storage(),
        authorization: %{module: Policy, options: %{table: table}},
        operations: %{
          {"work", "1"} => Map.merge(%{module: Work, options: %{}, effect: :read_only}, entry)
        }
      ] ++ extra

    start_supervised!(Supervisor.child_spec({Loom, opts}, id: id))
  end

  defp new(name),
    do: Loom.Workflow.new(name, definition_version: "1", policy_version: "1", limits: @limits)

  defp waiting(name), do: new(name) |> Loom.Workflow.wait("hold", "go", 600_000)

  defp flow(name) do
    new(name)
    |> Loom.Workflow.operation("first", "work", "1", input: %{"name" => "first"})
    |> Loom.Workflow.operation("second", "work", "1",
      input: %{"name" => "second"},
      dependencies: ["first"]
    )
  end

  defp submit(c, definition, id, tags \\ []) do
    command = Loom.Workflow.submission(definition, id, id, %{"n" => id})
    command = if tags == [], do: command, else: Map.put(command, :tags, tags)
    {:ok, %{workflow_id: run}} = Loom.submit(c.i, c.ctx, command)
    run
  end

  defp waiting_run(c, name, id, tags \\ []) do
    run = submit(c, waiting(name), id, tags)
    eventually(fn -> hd(get(c, run).steps).status == :waiting_signal end)
    run
  end

  defp get(c, run) do
    {:ok, s} = Loom.get(c.i, c.ctx, run)
    s
  end

  defp await(c, run, status),
    do: {:ok, _} = Loom.Testing.await_status(c.i, c.ctx, run, status, timeout: 10_000)

  defp select(c, id, operation, selection, extra \\ %{}) do
    Loom.bulk_select(
      c.i,
      c.ctx,
      Map.merge(
        %{
          schema_version: 1,
          command_id: id,
          reason: "cleanup",
          operation: operation,
          selection: selection
        },
        extra
      )
    )
  end

  defp preview(c, operation, selection, extra \\ %{}),
    do:
      Loom.bulk_preview(
        c.i,
        c.ctx,
        Map.merge(%{operation: operation, selection: selection}, extra)
      )

  defp outcome(view, run), do: Enum.find(view.results, &(&1.workflow_id == run))

  defp listed(c, filters) do
    {:ok, %{workflows: runs}} = Loom.list(c.i, c.ctx, filters)
    runs |> Enum.map(& &1.workflow_id) |> Enum.sort()
  end

  defp eventually(fun) do
    Enum.find_value(1..400, fn _ -> fun.() || (Process.sleep(25) && nil) end) ||
      flunk("condition never held")
  end

  test "a preview counts what a search selects, and the batch cancels exactly those", c do
    a = for n <- 1..3, do: waiting_run(c, "agent-a", "a#{n}")
    b = for n <- 1..2, do: waiting_run(c, "agent-b", "b#{n}")

    assert {:ok, p} = preview(c, :cancel, %{name: "agent-a"})
    assert %{matched: 3, eligible: 3, selected: 3, limit: 100} = p
    # Newest first.
    assert Enum.map(p.sample, & &1.workflow_id) == Enum.reverse(a)
    assert Enum.all?(p.sample, &(&1.name == "agent-a" and &1.status == :running))
    assert {:ok, %{eligible: 0, matched: 3}} = preview(c, :unpause, %{name: "agent-a"})
    assert {:error, %{code: :empty_selection}} = preview(c, :cancel, %{})
    assert {:error, %{code: :empty_selection}} = preview(c, :cancel, %{scan_limit: 50})

    # One item's own cancel authority is refused; the others go ahead.
    [denied | allowed] = a
    :ets.insert(c.table, {{:cancel, denied}, true})
    assert {:ok, view} = select(c, "stop-a", :cancel, %{name: "agent-a"})
    assert view.operation == :cancel and view.status == :complete
    assert view.selection == %{name: "agent-a"} and view.limit == 100
    assert view.counts == %{accepted: 2, rejected: 1, pending: 0, withheld: 0}
    assert %{status: :rejected, code: :forbidden} = outcome(view, denied)
    for run <- allowed, do: assert(%{status: :accepted} = outcome(view, run))

    for run <- allowed, do: await(c, run, :cancelled)

    assert get(c, denied).status == :running
    assert Enum.all?(b, &(get(c, &1).status == :running))

    # The same command returns the same batch; a changed one under its ID conflicts.
    :ets.delete(c.table, {:cancel, denied})
    assert {:ok, ^view} = select(c, "stop-a", :cancel, %{name: "agent-a"})
    assert {:ok, ^view} = Loom.bulk_result(c.i, c.ctx, "stop-a")

    assert {:error, %{code: :idempotency_conflict}} =
             select(c, "stop-a", :cancel, %{name: "agent-b"})

    # Without a name the search also matches other text; the time range bounds it.
    assert {:ok, %{matched: 5}} = preview(c, :cancel, %{search: "agent"})

    assert {:ok, %{matched: 0}} =
             preview(c, :cancel, %{
               search: "agent",
               created_from_unix_ms: 0,
               created_before_unix_ms: 1
             })
  end

  test "a limit bounds the batch, its targets stay fixed, and pause, message and unpause apply",
       c do
    runs = for n <- 1..3, do: waiting_run(c, "batch", "p#{n}", ["batch"])
    [oldest | newest] = runs

    assert {:ok, %{selected: 2, eligible: 3}} = preview(c, :pause, %{tag: "batch"}, %{limit: 2})
    assert {:ok, paused} = select(c, "pause-2", :pause, %{tag: "batch"}, %{limit: 2})
    assert paused.counts.accepted == 2 and paused.limit == 2
    assert Enum.sort(Enum.map(paused.results, & &1.workflow_id)) == Enum.sort(newest)
    assert listed(c, status: :paused) == Enum.sort(newest)
    assert get(c, oldest).status == :running

    # A run that matches later is not added to an accepted batch.
    _late = waiting_run(c, "batch", "p4", ["batch"])
    assert {:ok, again} = select(c, "pause-2", :pause, %{tag: "batch"}, %{limit: 2})
    assert again.results == paused.results

    # A message goes to every running or paused run that matches.
    assert {:error, %{code: :value_required}} = select(c, "m0", :message, %{tag: "batch"})

    assert {:error, %{code: :option_not_allowed}} =
             select(c, "m0", :pause, %{tag: "batch"}, %{value: 1})

    assert {:error, %{code: :option_not_allowed}} =
             select(c, "m0", :cancel, %{tag: "batch"}, %{journal: :fresh})

    assert {:ok, sent} = select(c, "note", :message, %{tag: "batch"}, %{value: %{"hi" => 1}})
    assert sent.counts.accepted == 4
    assert Enum.all?(sent.results, &(&1.receipt.sequence == 1))

    assert {:ok, %{eligible: 2}} = preview(c, :unpause, %{tag: "batch"})
    assert {:ok, resumed} = select(c, "unpause", :unpause, %{tag: "batch"})
    assert resumed.counts.accepted == 2
    assert listed(c, status: :paused) == []

    # A status the operation does not apply to selects nothing.
    assert {:ok, %{results: []}} = select(c, "none", :unpause, %{status: :running})
  end

  test "failed runs are rewound from the step that failed, and a step can be named", c do
    :persistent_term.put(:loom_bulk_broken, true)
    on_exit(fn -> :persistent_term.erase(:loom_bulk_broken) end)
    failed = for n <- 1..2, do: submit(c, flow("flow"), "f#{n}")

    for run <- failed, do: await(c, run, :failed)

    :persistent_term.put(:loom_bulk_broken, false)
    done = submit(c, flow("flow"), "ok")
    await(c, done, :completed)

    assert {:ok, view} = select(c, "fix", :rewind, %{name: "flow"})
    assert view.counts == %{accepted: 2, rejected: 1, pending: 0, withheld: 0}
    assert %{status: :rejected, code: :no_unfinished_step} = outcome(view, done)

    for run <- failed do
      assert %{status: :accepted, step_id: "second", receipt: %{workflow_id: new}} =
               outcome(view, run)

      {:ok, rerun} = Loom.Testing.await_status(c.i, c.ctx, new, :completed, timeout: 10_000)
      assert rerun.rewound_from == %{workflow_id: run, step_id: "second"}
    end

    # The rewound runs are completed now; a named step rewinds completed runs too.
    assert {:ok, named} =
             select(c, "again", :rewind, %{name: "flow", status: :completed}, %{
               step_id: "first",
               limit: 1
             })

    assert [%{status: :accepted, step_id: "first"}] = named.results
  end

  test "suspended runs are resumed by search; retry needs a retry-safe attempt", c do
    # No outstanding capacity: each run is suspended before its first attempt.
    held = %{
      c
      | i: start(c.table, :held, [capacity: %{max_outstanding: 0}], %{reserve_microunits: 5})
    }

    d = flow("held")

    d =
      Map.put(%{d | limits: %{d.limits | max_cost_microunits: 100}}, :admission_policy, :suspend)

    runs = for n <- 1..2, do: submit(held, d, "h#{n}")
    for run <- runs, do: await(held, run, :suspended)

    assert {:ok, retried} = select(held, "retry", :retry, %{status: :suspended})
    assert retried.counts.rejected == 2
    assert Enum.all?(retried.results, &(&1.code == :attempt_not_retryable))

    {:ok, current} = Loom.outstanding_capacity(held.i, held.ctx)

    {:ok, _} =
      Loom.set_outstanding_capacity(held.i, held.ctx, %{
        schema_version: 1,
        command_id: "open",
        expected_revision: current.revision,
        max_outstanding: 4,
        reason: "room"
      })

    assert {:ok, %{eligible: 2}} = preview(held, :resume, %{name: "held"})
    assert {:ok, resumed} = select(held, "resume", :resume, %{name: "held"})
    assert resumed.counts.accepted == 2
    for run <- runs, do: await(held, run, :completed)
  end
end
