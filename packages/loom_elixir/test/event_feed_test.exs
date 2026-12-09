# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomEventFeedTest do
  # The event feed is filtered, counted and paged by the store: the rows are
  # exactly each run's own events, within scope and read authority, and paging,
  # filters, cursors and the scan limits hold. Runs on ETS and on PostgreSQL.
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(action, _, resource, %{table: table}) do
      if :ets.member(table, {action, resource[:workflow_id]}), do: :deny, else: :allow
    end
  end

  defmodule Work do
    def execute(envelope, _),
      do: Loom.Operation.result(envelope, :completed, %{}, receipt_ref: "r")
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "feed"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 4,
    max_attempts: 1,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    table = :ets.new(:denied, [:public, :set])

    i =
      start_supervised!(
        {Loom,
         [
           id: Loom.PostgresTestStorage.id(),
           storage: Loom.PostgresTestStorage.storage(),
           authorization: %{module: Policy, options: %{table: table}},
           operations: %{
             {"work", "1"} => %{module: Work, options: %{}, effect: :idempotent_mutation}
           }
         ]}
      )

    %{i: i, denied: table}
  end

  defp run(i, context, name) do
    d =
      Loom.Workflow.new(name, definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("a", "work", "1", input: %{})
      |> Loom.Workflow.operation("b", "work", "1", input: %{}, dependencies: ["a"])

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, context, Loom.Workflow.submission(d, name, name, %{}))

    {:ok, _} = Loom.Testing.await_status(i, context, run, :completed, timeout: 10_000)
    run
  end

  defp own_events(i, context, run) do
    {:ok, %{events: events}} = Loom.events(i, context, run, limit: 100)
    Enum.map(events, &{run, &1.sequence, to_string(&1.type)})
  end

  defp rows(entries), do: Enum.map(entries, &{&1.workflow_id, &1.sequence, &1.type})

  # Every page of the feed, following its cursors.
  defp all_pages(i, context, opts, cursor \\ "", acc \\ []) do
    {:ok, page} = Loom.event_feed(i, context, [limit: 7, cursor: cursor] ++ opts)
    acc = acc ++ page.entries
    if page.has_more, do: all_pages(i, context, opts, page.next_cursor, acc), else: acc
  end

  test "the feed holds exactly each visible run's events, newest first", %{i: i, denied: denied} do
    runs = for n <- 1..4, do: run(i, @context, "feed-#{n}")
    other = put_in(@context.scope.resource, "elsewhere")
    stranger = run(i, other, "feed-other")

    # A run the caller may not read stays out of the feed.
    [hidden | visible] = runs
    :ets.insert(denied, {{:read, hidden}})

    expected = Enum.flat_map(visible, &own_events(i, @context, &1))
    entries = all_pages(i, @context, [])
    assert Enum.sort(rows(entries)) == Enum.sort(expected)
    assert length(entries) == length(Enum.uniq(rows(entries)))

    keys = Enum.map(entries, &{-&1.at_unix_ms, &1.workflow_id, -&1.sequence})
    assert keys == Enum.sort(keys)
    assert Enum.all?(entries, &(&1.name =~ "feed-"))

    # Another scope sees only its own run.
    assert Enum.sort(rows(all_pages(i, other, []))) == Enum.sort(own_events(i, other, stranger))

    # Search and type filters narrow the same rows.
    [target | _] = visible

    assert rows(all_pages(i, @context, search: target)) |> Enum.sort() ==
             Enum.sort(own_events(i, @context, target))

    submitted = all_pages(i, @context, type: "workflow_submitted")
    assert Enum.sort(Enum.map(submitted, & &1.workflow_id)) == Enum.sort(visible)

    # The store counts and pages the events: the event scan limit bounds the
    # events read in full, not the events counted. The scan limit bounds runs.
    total = length(expected)
    assert {:ok, %{total: ^total}} = Loom.event_feed(i, @context, event_scan_limit: div(total, 2))
    assert {:ok, %{total: ^total}} = Loom.event_feed(i, @context, scan_limit: 4)

    assert {:error, %{code: :query_limit_exceeded}} =
             Loom.event_feed(i, @context, scan_limit: 3)

    # A cursor expires when the feed's events change.
    {:ok, %{next_cursor: cursor}} = Loom.event_feed(i, @context, limit: 2)
    assert {:ok, %{entries: [_, _]}} = Loom.event_feed(i, @context, limit: 2, cursor: cursor)
    run(i, @context, "feed-late")

    assert {:error, %{code: :stale_cursor}} =
             Loom.event_feed(i, @context, limit: 2, cursor: cursor)

    assert {:ok, %{entries: []}} = Loom.scheduled_runs(i, @context)
  end
end
