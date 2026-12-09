# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomListPageTest do
  # `totals: false`: pages of runs that read no further than they need show the same
  # runs, in the same order, as the list that computes totals of all of them.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    # One run is hidden from everyone.
    def authorize(:read, _, %{workflow_id: id}, %{hidden: table}),
      do: if(:ets.member(table, id), do: :deny, else: :allow)

    def authorize(_, _, _, _), do: :allow
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "pages"},
    actor: %{id: "reader", authority_ref: "grant"}
  }

  setup do
    hidden = :ets.new(:hidden, [:public])

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{hidden: hidden}}}
      )

    limits = %{
      max_steps: 1,
      max_attempts: 1,
      max_duration_ms: 600_000,
      max_output_bytes: 4096,
      max_cost_microunits: 0
    }

    runs =
      for n <- 1..23 do
        d =
          Loom.Workflow.new("w#{rem(n, 3)}",
            definition_version: "1",
            policy_version: "1",
            limits: limits
          )
          |> Loom.Workflow.wait("hold", "go", 600_000)

        tags = if n == 2, do: [tags: ["rare"]], else: []
        command = Loom.Workflow.submission(d, "r#{n}", "r#{n}", %{"n" => n}, tags)
        {:ok, %{workflow_id: id}} = Loom.submit(i, @context, command)
        id
      end

    # Of another scope, in between.
    other = put_in(@context.scope.resource, "elsewhere")
    d = Loom.Workflow.new("w0", definition_version: "1", policy_version: "1", limits: limits)
    d = Loom.Workflow.wait(d, "hold", "go", 600_000)
    {:ok, _} = Loom.submit(i, other, Loom.Workflow.submission(d, "o", "o", %{}))
    :ets.insert(hidden, {Enum.at(runs, 10)})
    %{i: i, runs: runs}
  end

  defp pages(i, options, cursor \\ "", found \\ [], count \\ 1) do
    {:ok, page} = Loom.list(i, @context, [totals: false, cursor: cursor] ++ options)
    assert page.aggregate == :null
    assert length(page.workflows) <= options[:limit]
    found = found ++ Enum.map(page.workflows, & &1.workflow_id)
    assert count < 100

    if page.has_more,
      do: pages(i, options, page.next_cursor, found, count + 1),
      else: {found, count}
  end

  test "pages without totals show the runs of the list with them", c do
    now = System.os_time(:millisecond)
    {:ok, %{workflows: [_, middle | _]}} = Loom.list(c.i, @context, order: :created_desc)

    for filter <- [
          [],
          [name: "w1"],
          [tag: "rare"],
          [tag: "none"],
          [search: "r1"],
          [status: :completed],
          [where: [%{path: ["input", "n"], gt: 15}]],
          [created_from_unix_ms: 0, created_before_unix_ms: middle.created_at_unix_ms],
          [created_from_unix_ms: middle.created_at_unix_ms, created_before_unix_ms: now + 60_000]
        ],
        limit <- [1, 4, 100],
        scan <- [[], [scan_limit: 1], [scan_limit: 5]] do
      {:ok, all} = Loom.list(c.i, @context, [order: :created_desc, limit: 100] ++ filter)
      expected = Enum.map(all.workflows, & &1.workflow_id)
      assert {^expected, _} = pages(c.i, [limit: limit] ++ filter ++ scan)
    end

    {found, 6} = pages(c.i, limit: 4)
    assert length(found) == 22
    refute Enum.at(c.runs, 10) in found
  end

  test "a page without totals reads no more than its limit of runs", c do
    # The list with totals is refused here.
    assert {:error, %{code: :query_limit_exceeded}} = Loom.list(c.i, @context, scan_limit: 10)
    assert {:ok, page} = Loom.list(c.i, @context, totals: false, scan_limit: 10, limit: 4)
    assert length(page.workflows) == 4

    assert {:ok, %{workflows: [], has_more: true, next_cursor: next}} =
             Loom.list(c.i, @context, totals: false, tag: "rare", scan_limit: 10)

    assert next != ""
  end

  test "what needs every run is refused, and a cursor keeps to its filters", c do
    for options <- [[order: :workflow_id], [include_usage: true], [include_execution: true]] do
      assert {:error, %{code: :invalid_input, reason: :totals_required}} =
               Loom.list(c.i, @context, [totals: false] ++ options)
    end

    {:ok, page} = Loom.list(c.i, @context, totals: false, limit: 2)
    again = [totals: false, cursor: page.next_cursor, name: "w1"]
    assert {:error, %{code: :invalid_cursor}} = Loom.list(c.i, @context, again)
    # Either kind of page goes on from the other's.
    assert {:ok, %{workflows: [_ | _]}} =
             Loom.list(c.i, @context, order: :created_desc, cursor: page.next_cursor)
  end
end
