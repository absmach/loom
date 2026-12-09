# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.UsageContributorsTest do
  use ExUnit.Case, async: false
  require Record

  Record.defrecordp(
    :project,
    Record.extract(:project, from: "../../apps/loom_store/include/loom_store.hrl")
  )

  defmodule Policy do
    def authorize(action, _, resource, %{table: table}) do
      case :ets.take(table, {:during, action}) do
        [{_, fun}] -> fun.()
        [] -> :ok
      end

      if :ets.member(table, {action, resource[:workflow_id]}), do: :deny, else: :allow
    end
  end

  defmodule Operation do
    def execute(envelope, options) do
      n = envelope.input["workflow"]["usage"]

      if is_integer(n) do
        {:ok, _} =
          Loom.Measurements.report(options, %{
            schema_version: 1,
            status: :reported,
            counters: [%{name: "input_tokens", unit: "tokens", value: n}]
          })
      end

      fields =
        if is_integer(n),
          do: [usage_microunits: n, receipt_ref: "private-" <> envelope.attempt_id],
          else: []

      Loom.Operation.result(envelope, :completed, %{}, fields)
    end
  end

  setup do
    table = :ets.new(:usage_policy, [:public])

    options = [
      id: "usage-pages-" <> unique(),
      storage: Loom.PostgresTestStorage.storage(),
      budget_microunits: 1000,
      authorization: %{module: Policy, options: %{table: table}},
      operations: %{
        {"fixture.draft", "1"} => %{
          module: Operation,
          options: %{},
          effect: :read_only,
          reserve_microunits: 20
        }
      }
    ]

    instance = start_supervised!({Loom, options})

    context = %{
      schema_version: 1,
      scope: %{application: "usage", tenant: "test", resource: "r"},
      actor: %{id: "operator", authority_ref: "grant"}
    }

    %{i: instance, c: context, table: table, options: options}
  end

  defp unique, do: Base.encode16(:crypto.strong_rand_bytes(10), case: :lower)

  defp submit(t, n) do
    definition = put_in(Loom.Testing.fixture(), [:limits, :max_cost_microunits], 1000)
    definition = %{definition | steps: [hd(definition.steps)]}

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        t.i,
        t.c,
        Loom.Workflow.submission(definition, unique(), unique(), %{"usage" => n})
      )

    {:ok, run} = Loom.Testing.await_status(t.i, t.c, id, :completed)
    run
  end

  defp opts,
    do: [
      created_from_unix_ms: 0,
      created_before_unix_ms: 9_007_199_254_740_991,
      include_usage: true,
      include_contributors: true,
      contributor_limit: 1
    ]

  defp usage(t, extra \\ []) do
    {:ok, %{usage: value}} = Loom.aggregate(t.i, t.c, Keyword.merge(opts(), extra))
    value
  end

  test "pages sum to the coherent aggregate; unknown and zero are distinct and exact attempts are readable",
       t do
    runs = for n <- [0, 7, :null], do: submit(t, n)
    page1 = usage(t)
    page2 = usage(t, contributor_cursor: page1.contributors.next_cursor)
    page3 = usage(t, contributor_cursor: page2.contributors.next_cursor)
    assert page1.verified_usage_microunits == 7
    assert page1.total_usage_microunits == :null
    assert page1.reserved_microunits == 20
    assert page1.verified_count == 2 and page1.reserved_count == 1
    assert page1.contributors.snapshot == page3.contributors.snapshot
    refute page3.contributors.has_more
    rows = Enum.flat_map([page1, page2, page3], & &1.contributors.entries)
    assert length(Enum.uniq_by(rows, & &1.attempt_id)) == 3

    assert Enum.sort(Enum.map(rows, & &1.workflow_id)) ==
             Enum.sort(Enum.map(runs, & &1.workflow_id))

    assert Enum.sum(
             for r <- rows, is_integer(r.budget.usage_microunits), do: r.budget.usage_microunits
           ) == page1.verified_usage_microunits

    for row <- rows do
      {:ok, evidence} = Loom.attempt(t.i, t.c, row.workflow_id, row.step_id, row.attempt_id)
      assert evidence.budget == row.budget
      refute :erlang.term_to_binary(evidence) =~ "private-"
    end

    assert usage(t, attempt_scan_limit: 2).status == :query_limit_exceeded
    assert usage(t, contributor_cursor: "malformed").contributors == %{status: :snapshot_changed}

    assert {:error, %{code: :invalid_input}} =
             Loom.aggregate(t.i, t.c, opts() ++ [contributor_limit: 101])

    assert {:ok, %{usage: ordinary}} =
             Loom.aggregate(t.i, t.c, Keyword.put(opts(), :include_contributors, false))

    refute Map.has_key?(ordinary, :contributors)
  end

  test "corrections invalidate old pages; durable history preserves original receipts and excludes private content",
       t do
    run = submit(t, 0)
    old = usage(t)
    [row] = old.contributors.entries

    {:ok, command} =
      Loom.Workflow.usage_correction(
        run,
        "draft",
        row.attempt_id,
        unique(),
        9,
        "secret-correction",
        "private correction reason"
      )

    {:ok, _} = Loom.correct_usage(t.i, t.c, command)
    changed = usage(t, contributor_cursor: old.contributors.next_cursor)
    assert changed.total_usage_microunits == 9
    assert changed.contributors == %{status: :snapshot_changed}
    assert usage(t).contributors.entries |> hd() |> get_in([:budget, :usage_microunits]) == 9
    {:ok, evidence} = Loom.attempt(t.i, t.c, run.workflow_id, "draft", row.attempt_id)
    history = evidence.usage_history
    assert history.original_usage_microunits == 0 and history.effective_usage_microunits == 9
    assert history.original_receipt_fingerprint == sha("private-" <> row.attempt_id)

    assert [
             %{number: 1, previous_usage_microunits: 0, usage_microunits: 9, actor_id: "operator"} =
               correction
           ] = history.corrections

    assert correction.receipt_fingerprint == sha("secret-correction")
    assert is_integer(correction.corrected_at_unix_ms)
    serialized = :erlang.term_to_binary(evidence)

    for private <- [
          "secret-correction",
          "private correction reason",
          "receipt_ref",
          "authority_ref"
        ],
        do: refute(serialized =~ private)

    {:ok, _} = Loom.correct_usage(t.i, t.c, command)
    {:ok, repeated} = Loom.attempt(t.i, t.c, run.workflow_id, "draft", row.attempt_id)
    assert repeated.usage_history == history
  end

  test "scope, actor, filters and current read authority bind pages and never leak revoked contributors",
       t do
    first = submit(t, 3)
    submit(t, 4)
    old = usage(t)
    token = old.contributors.next_cursor

    assert usage(t, contributor_cursor: token, search: "does-not-match").contributors.status ==
             :snapshot_changed

    other = %{t | c: put_in(t.c, [:actor, :id], "another")}
    assert usage(other, contributor_cursor: token).contributors.status == :snapshot_changed
    other = %{t | c: put_in(t.c, [:scope, :resource], "other")}
    assert usage(other, contributor_cursor: token).total_attempts == 0
    :ets.insert(t.table, {{:read, first.workflow_id}, true})
    current = usage(t, contributor_cursor: token)
    assert current.total_attempts == 1 and current.verified_usage_microunits == 4
    assert current.contributors.status == :snapshot_changed
    assert Enum.all?(usage(t).contributors.entries, &(&1.workflow_id != first.workflow_id))
    :ets.insert(t.table, {{:list, nil}, true})
    assert {:error, %{code: :forbidden}} = Loom.aggregate(t.i, t.c, opts())
  end

  test "cohort mutation during authorization fails closed rather than mixing selection and accounting",
       t do
    run = submit(t, 1)
    store = :loom_services.store(:loom_instance.options(t.i))

    :ets.insert(t.table, {{:during, :read},
     fn ->
       {:ok, record} = :loom_store.get(store, :projects, run.workflow_id)
       metadata = :loom_workflow.metadata(record)
       # A test-only concurrent revision change after candidate discovery.

       :ok =
         :loom_store.put(
           store,
           :projects,
           project(record,
             planning_context: %{workflow: %{metadata | revision: metadata.revision + 1}}
           )
         )
     end})

    assert usage(t).status == :cohort_changed
  end

  @tag skip: System.get_env("LOOM_PG_ENGINE_TEST") != "1"
  test "PostgreSQL restart preserves settlement, corrections and contributor identity", t do
    run = submit(t, 4)
    [row] = usage(t).contributors.entries

    {:ok, command} =
      Loom.Workflow.usage_correction(
        run,
        "draft",
        row.attempt_id,
        unique(),
        2,
        "restart-proof",
        "adjustment"
      )

    {:ok, _} = Loom.correct_usage(t.i, t.c, command)
    before = usage(t)
    {:ok, evidence} = Loom.attempt(t.i, t.c, run.workflow_id, "draft", row.attempt_id)
    stop_supervised!({Loom.Instance, t.options[:id]})
    next = start_supervised!({Loom, t.options})
    {:ok, reopened} = Loom.attempt(next, t.c, run.workflow_id, "draft", row.attempt_id)
    assert reopened.usage_history == evidence.usage_history
    assert usage(%{t | i: next}).contributors == before.contributors
    assert usage(%{t | i: next}).total_usage_microunits == 2
  end

  defp sha(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
end
