# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomRecoverBuildTest do
  # Bad-deploy recovery rewinds every run a bad worker build touched, once: a
  # child through its parent, past any limit in later commands, and however many
  # other runs the scope holds.
  use ExUnit.Case, async: false
  @moduletag :capture_log

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Local do
    @behaviour Loom.Operation
    def execute(envelope, _), do: Loom.Operation.result(envelope, :completed, %{})
  end

  # The first turn continues as a new run, the second finishes.
  defmodule Session do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      if envelope.input["workflow"]["turn"] == 1,
        do: Loom.Journal.continue_as_new(options, %{"turn" => 2}),
        else: Loom.Operation.result(envelope, :completed, %{})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "recover-build"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 8,
    max_attempts: 1,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         remote: %{max_outstanding: 64, recovery: :explicit},
         operations: %{
           {"remote", "1"} => %{
             module: Local,
             options: %{},
             effect: :idempotent_mutation,
             dispatch: :remote
           },
           {"local", "1"} => %{module: Local, options: %{}, effect: :read_only},
           {"session", "1"} => %{
             module: Session,
             options: %{},
             effect: :read_only,
             journaled: true
           }
         }}
      )

    build(i, "v1")
    %{i: i}
  end

  test "a run whose child the build broke is recovered, not the child alone", %{i: i} do
    child = flow("child") |> Loom.Workflow.operation("work", "remote", "1")

    middle = flow("middle") |> Loom.Workflow.child("inner", child, %{}, [])

    parent =
      flow("parent")
      |> Loom.Workflow.operation("before", "local", "1")
      |> Loom.Workflow.child("outer", middle, %{}, ["before"])

    run = submit(i, parent, "tree")
    inner = work(i, "v1", :failed)
    finished(i, run, :failed)
    build(i, "v2")

    assert {:ok, %{status: :complete, results: [row]}} = recover(i, "all")

    assert %{workflow_id: ^run, status: :accepted, step_id: "outer", rerun_steps: ["outer"]} = row
    assert %{reused_steps: ["before"], rerun_steps: ["outer"]} = row.receipt

    # The good build runs the new child and the recovered run completes.
    refute work(i, "v2", :completed) == inner
    finished(i, row.receipt.workflow_id, :completed)

    # Naming the child says which run to recover instead.
    assert {:ok, %{results: [row]}} = recover(i, "child", workflow_ids: [inner])

    assert %{status: :rejected, code: :recover_parent_run, parent_workflow_id: ^run} = row
  end

  test "a command that reaches its limit is followed by one that takes the next runs", %{i: i} do
    runs =
      for n <- 1..5 do
        run = submit(i, one(), "r-#{n}")
        ^run = work(i, "v1", if(rem(n, 2) == 0, do: :completed, else: :failed))
        finished(i, run, if(rem(n, 2) == 0, do: :completed, else: :failed))
        Process.sleep(2)
        run
      end

    build(i, "v2")
    options = [statuses: [:failed, :completed], limit: 2]
    taken = fn id -> for r <- results(recover(i, id, options)), do: {r.workflow_id, r.status} end

    # Newest first, whatever their status.
    [r1, r2, r3, r4, r5] = runs
    assert Enum.sort(taken.("first")) == Enum.sort([{r5, :accepted}, {r4, :accepted}])
    assert Enum.sort(taken.("second")) == Enum.sort([{r3, :accepted}, {r2, :accepted}])
    assert taken.("third") == [{r1, :accepted}]
    assert taken.("fourth") == []

    # Naming a recovered run answers with its recovery instead of repeating it.
    [%{receipt: %{workflow_id: again}}] = results(Loom.bulk_result(i, @context, "third"))

    assert [%{status: :rejected, code: :already_recovered, recovered_as: ^again}] =
             results(recover(i, "named", workflow_ids: [r1], statuses: [:failed, :completed]))
  end

  test "runs the build never touched do not use up the limit", %{i: i} do
    run = submit(i, one(), "touched")
    ^run = work(i, "v1", :failed)
    finished(i, run, :failed)

    local = flow("local") |> Loom.Workflow.operation("a", "local", "1")
    for n <- 1..4, do: finished(i, submit(i, local, "untouched-#{n}"), :completed)
    build(i, "v2")

    assert [%{workflow_id: ^run, status: :accepted}] =
             results(recover(i, "one", statuses: [:failed, :completed], limit: 1))
  end

  test "an unpinned run the build ran is found too", %{i: i} do
    upgrading =
      Loom.Workflow.new("upgrading",
        definition_version: "1",
        policy_version: "1",
        limits: @limits,
        versioning: :auto_upgrade
      )
      |> Loom.Workflow.operation("work", "remote", "1")

    run = submit(i, upgrading, "unpinned")
    ^run = work(i, "v1", :failed)
    finished(i, run, :failed)
    build(i, "v2")
    assert [%{workflow_id: ^run, status: :accepted}] = results(recover(i, "unpinned"))
  end

  test "every named run is answered, past the default limit", %{i: i} do
    local = flow("local") |> Loom.Workflow.operation("a", "local", "1")
    runs = for n <- 1..60, do: submit(i, local, "n-#{n}")
    for run <- runs, do: finished(i, run, :completed)
    build(i, "v2")

    rows = results(recover(i, "named", workflow_ids: runs, statuses: [:completed]))
    assert Enum.sort(Enum.map(rows, & &1.workflow_id)) == Enum.sort(runs)
    assert Enum.all?(rows, &(&1.code == :no_attempt_on_build))
  end

  test "recovery needs a current build, so no worker of the bad one claims the rerun", %{i: i} do
    run = submit(i, one(), "unset")
    ^run = work(i, "v1", :failed)
    finished(i, run, :failed)
    build(i, :null)
    assert {:error, %{code: :current_build_required}} = recover(i, "unset")

    build(i, "v2")
    assert {:ok, view} = recover(i, "unset")
    assert [%{workflow_id: ^run, status: :accepted}] = view.results

    # A finished command answers the same rows whatever build is current.
    build(i, "v1")
    assert {:ok, ^view} = recover(i, "unset")
  end

  test "a continued run is recovered once, through the run that continued it", %{i: i} do
    # The build's step comes before the one that continues: rerunning it
    # continues again.
    chained =
      flow("chained")
      |> Loom.Workflow.operation("work", "remote", "1")
      |> Loom.Workflow.operation("turn", "session", "1", dependencies: ["work"])

    # Here the continuing step is untouched and keeps its successor.
    beside =
      flow("beside")
      |> Loom.Workflow.operation("work", "remote", "1")
      |> Loom.Workflow.operation("turn", "session", "1")

    first = submit(i, chained, "chained", %{"turn" => 1})
    ^first = work(i, "v1", :completed)
    finished(i, first, :completed)
    second = work(i, "v1", :completed)
    finished(i, second, :completed)

    side = submit(i, beside, "beside", %{"turn" => 1})
    sides = [work(i, "v1", :completed), work(i, "v1", :completed)]
    assert side in sides
    for run <- sides, do: finished(i, run, :completed)
    build(i, "v2")

    rows = results(recover(i, "chains", statuses: [:completed]))
    assert Enum.all?(rows, &(&1.status == :accepted))
    assert Enum.sort(Enum.map(rows, & &1.workflow_id)) == Enum.sort([first | sides])
    refute second in Enum.map(rows, & &1.workflow_id)
  end

  @tag :postgres
  @tag timeout: 120_000
  test "a command that cannot read the runs fixes nothing and works when sent again", %{i: i} do
    run = submit(i, one(), "locked")
    ^run = work(i, "v1", :failed)
    finished(i, run, :failed)
    build(i, "v2")

    {:ok, c} =
      :loom_pg_connection.open(%{
        host: "127.0.0.1",
        port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
        database: "loom_pg3",
        username: "loom_runtime",
        password: System.fetch_env!("LOOM_PG_TEST_RUNTIME_PASSWORD"),
        tls: :local
      })

    {:ok, _, _} = :loom_pg_connection.query(c, "BEGIN", [])

    {:ok, _, _} =
      :loom_pg_connection.query(c, "LOCK TABLE loom.attempts IN ACCESS EXCLUSIVE MODE", [])

    assert {:error, %{code: :unavailable}} = recover(i, "locked")
    {:ok, _, _} = :loom_pg_connection.query(c, "ROLLBACK", [])
    :epgsql.close(c)

    assert {:error, %{code: :not_found}} = Loom.bulk_result(i, @context, "locked")
    assert [%{workflow_id: ^run, status: :accepted}] = results(recover(i, "locked"))
  end

  defp flow(name),
    do: Loom.Workflow.new(name, definition_version: "1", policy_version: "1", limits: @limits)

  defp one, do: flow("one") |> Loom.Workflow.operation("work", "remote", "1")

  defp submit(i, definition, id, input \\ %{}) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, input))

    run
  end

  defp build(i, build) do
    {:ok, %{revision: revision}} = Loom.worker_build(i, @context)

    {:ok, _} =
      Loom.set_worker_build(i, @context, %{
        command_id: "build-#{revision}",
        expected_revision: revision,
        current: build,
        reason: "deploy"
      })
  end

  defp recover(i, id, options \\ []) do
    command = %{schema_version: 1, command_id: id, bad_build: "v1", reason: "v1 is bad"}
    Loom.recover_build(i, @context, Map.merge(command, Map.new(options)))
  end

  defp results({:ok, %{status: :complete, results: rows}}), do: rows

  # A worker of `build` runs the next attempt offered; returns its run.
  defp work(i, build, outcome) do
    query = %{operations: [%{operation: "remote", version: "1"}], build_id: build}

    [attempt | _] =
      eventually(fn ->
        {:ok, %{attempts: found}} = Loom.Workers.discover(i, @context, query)
        found != [] && found
      end)

    claim = %{
      workflow_id: attempt.workflow_id,
      attempt_id: attempt.attempt_id,
      claim_id: "claim-#{attempt.attempt_id}"
    }

    {:ok, _} = Loom.Workers.claim(i, @context, Map.put(claim, :build_id, build))
    {:ok, _} = Loom.Workers.start(i, @context, claim)

    result = %{outcome: outcome, output: %{}, receipt_ref: "r"}
    result = if outcome == :failed, do: Map.put(result, :retryable, false), else: result
    {:ok, _} = Loom.Workers.complete(i, @context, Map.merge(claim, result))
    attempt.workflow_id
  end

  defp finished(i, run, status) do
    eventually(fn ->
      {:ok, snap} = Loom.get(i, @context, run)
      snap.status == status
    end)
  end

  defp eventually(fun, tries \\ 500) do
    case fun.() do
      falsy when falsy in [false, nil] and tries > 0 ->
        Process.sleep(20)
        eventually(fun, tries - 1)

      falsy when falsy in [false, nil] ->
        flunk("condition not reached")

      value ->
        value
    end
  end
end
