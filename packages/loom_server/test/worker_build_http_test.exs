# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.WorkerBuildHttpTest do
  # Worker versioning: runs pin to the scope's current worker build at submission,
  # only workers reporting that build claim their attempts, and auto_upgrade runs
  # follow the current build.
  use ExUnit.Case, async: false
  alias Loom.Client.Worker, as: W

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Local do
    def execute(e, _), do: Loom.Operation.result(e, :completed, %{})
  end

  # Hands each notification to the test.
  defmodule Recorder do
    @behaviour Loom.Notifier
    def notify(package, _) do
      send(:persistent_term.get(:worker_build_test), {:notified, package})
      :ok
    end
  end

  @scope %{application: "app", tenant: "tenant", resource: "runs"}
  @limits %{
    max_steps: 4,
    max_attempts: 1,
    max_duration_ms: 60_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    :persistent_term.put(:worker_build_test, self())
    entry = %{module: Local, options: %{}, effect: :idempotent_mutation, dispatch: :remote}

    start_supervised!(
      {Loom,
       id: "worker-build-http-#{System.unique_integer([:positive])}",
       name: __MODULE__.Instance,
       storage: Loom.ServerTestStorage.storage(),
       remote: %{max_outstanding: 16, recovery: :explicit},
       authorization: %{module: Policy, options: %{}},
       notification: %{
         types: [:build_rolled_back],
         adapter: Recorder,
         adapter_options: %{},
         poll_ms: 50
       },
       operations: %{{"fixture.a", "1"} => entry, {"fixture.b", "1"} => entry}}
    )

    two = fn name, options ->
      Loom.Workflow.new(
        name,
        [definition_version: "1", policy_version: "1", limits: @limits] ++ options
      )
      |> Loom.Workflow.operation("a", "fixture.a", "1")
      |> Loom.Workflow.operation("b", "fixture.b", "1", dependencies: ["a"])
    end

    child =
      Loom.Workflow.new("child", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("b", "fixture.b", "1")

    parent =
      Loom.Workflow.new("parent", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("a", "fixture.a", "1")
      |> Loom.Workflow.child("c", child, %{}, ["a"])

    definitions = %{
      {"parent", "1"} => parent,
      {"pinned", "1"} => two.("pinned", []),
      {"upgrading", "1"} => two.("upgrading", versioning: :auto_upgrade)
    }

    server =
      start_supervised!(
        {Loom.Server,
         [
           instance: __MODULE__.Instance,
           workflows: definitions,
           http: [port: 0],
           authenticate: fn
             "app" -> {:ok, principal([:application], Map.keys(definitions))}
             "ops" -> {:ok, principal([:operator], Map.keys(definitions))}
             "worker" -> {:ok, principal([:worker], Map.keys(definitions))}
             _ -> :error
           end
         ]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"

    %{
      app: %{url: url, token: "app"},
      ops: %{url: url, token: "ops"},
      worker: %{url: url, token: "worker"}
    }
  end

  @v1 %{"worker_instance" => "w-v1", "build_id" => "v1"}
  @v2 %{"worker_instance" => "w-v2", "build_id" => "v2"}
  @plain %{"worker_instance" => "w-plain"}

  test "without a current build any worker claims; the setting is revisioned and idempotent",
       c do
    run = submit(c.app, "pinned", "free")
    assert %{"worker_build" => nil} = summary(c.app, run)
    assert eventually(fn -> attempt_for(c.worker, run, @v2, "fixture.a") end)
    assert attempt_for(c.worker, run, @plain, "fixture.a")

    assert {:ok, %{"current" => nil, "revision" => 0}} = Loom.Client.worker_build(c.ops)
    command = set_command("set-1", 0, "v1")
    assert {:ok, receipt} = Loom.Client.set_worker_build(c.ops, command)
    assert %{"current" => "v1", "previous" => nil, "revision" => 1} = receipt
    assert {:ok, ^receipt} = Loom.Client.set_worker_build(c.ops, command)
    assert {:ok, ^receipt} = Loom.Client.worker_build_result(c.ops, "set-1")

    assert code(Loom.Client.set_worker_build(c.ops, set_command("set-2", 0, "v2"))) ==
             {409, "stale_revision"}

    assert {:ok, %{"current" => "v1", "revision" => 1}} = Loom.Client.worker_build(c.ops)
    assert code(Loom.Client.worker_build(c.app)) == {403, "forbidden"}

    # The run submitted before any build was current follows the current build.
    assert attempt_for(c.worker, run, @plain, "fixture.a") == false
    assert attempt_for(c.worker, run, @v1, "fixture.a")
  end

  test "a pinned run stays on its build across a deployment; new runs take the new build",
       c do
    {:ok, _} = Loom.Client.set_worker_build(c.ops, set_command("to-v1", 0, "v1"))
    old = submit(c.app, "pinned", "old")
    assert %{"worker_build" => "v1"} = summary(c.app, old)

    first = eventually(fn -> attempt_for(c.worker, old, @v1, "fixture.a") end)
    assert attempt_for(c.worker, old, @v2, "fixture.a") == false
    assert attempt_for(c.worker, old, @plain, "fixture.a") == false

    assert code(W.claim(c.worker, identity(first, "v2-claim", @v2))) ==
             {409, "placement_mismatch"}

    # Deploy v2 while the old run is between steps.
    {:ok, _} = Loom.Client.set_worker_build(c.ops, set_command("to-v2", 1, "v2"))
    work(c.worker, first, @v1)
    second = eventually(fn -> attempt_for(c.worker, old, @v1, "fixture.b") end)
    assert attempt_for(c.worker, old, @v2, "fixture.b") == false
    assert {:ok, claimed} = W.claim(c.worker, identity(second, "v1-b", @v1))
    assert claimed["envelope"]

    new = submit(c.app, "pinned", "new")
    assert %{"worker_build" => "v2"} = summary(c.app, new)
    assert eventually(fn -> attempt_for(c.worker, new, @v2, "fixture.a") end)
    assert attempt_for(c.worker, new, @v1, "fixture.a") == false

    # What the old build still has to finish.
    assert {:ok, %{"workflows" => [%{"workflow_id" => ^old}]}} =
             Loom.Client.list(c.app, worker_build: "v1")
  end

  test "auto_upgrade runs are never pinned and follow the current build", c do
    {:ok, _} = Loom.Client.set_worker_build(c.ops, set_command("to-v1", 0, "v1"))
    run = submit(c.app, "upgrading", "up")
    assert %{"worker_build" => nil} = summary(c.app, run)
    first = eventually(fn -> attempt_for(c.worker, run, @v1, "fixture.a") end)

    {:ok, _} = Loom.Client.set_worker_build(c.ops, set_command("to-v2", 1, "v2"))
    # Already queued, the attempt now belongs to v2.
    assert attempt_for(c.worker, run, @v1, "fixture.a") == false

    assert code(W.claim(c.worker, identity(first, "v1-claim", @v1))) ==
             {409, "placement_mismatch"}

    work(c.worker, first, @v2)
    assert eventually(fn -> attempt_for(c.worker, run, @v2, "fixture.b") end)
  end

  test "a child started after a deployment inherits its parent's build", c do
    {:ok, _} = Loom.Client.set_worker_build(c.ops, set_command("to-v1", 0, "v1"))
    run = submit(c.app, "parent", "parent")
    first = eventually(fn -> attempt_for(c.worker, run, @v1, "fixture.a") end)
    {:ok, _} = Loom.Client.set_worker_build(c.ops, set_command("to-v2", 1, "v2"))
    work(c.worker, first, @v1)

    child =
      eventually(fn ->
        {:ok, %{"workflows" => rows}} = Loom.Client.list(c.app)
        Enum.find(rows, false, &(&1["name"] == "child"))
      end)

    assert child["worker_build"] == "v1"
    id = child["workflow_id"]
    assert eventually(fn -> attempt_for(c.worker, id, @v1, "fixture.b") end)
    assert attempt_for(c.worker, id, @v2, "fixture.b") == false
  end

  test "runs a bad build ran are rewound onto the good build from its first step", c do
    {:ok, _} = Loom.Client.set_worker_build(c.ops, set_command("to-v1", 0, "v1"))
    bad = submit(c.app, "pinned", "bad")
    good = submit(c.app, "pinned", "good")

    # v1 completes step a of both runs, then fails b of one and completes the other.
    for run <- [bad, good] do
      work(c.worker, eventually(fn -> attempt_for(c.worker, run, @v1, "fixture.a") end), @v1)
    end

    fail(c.worker, eventually(fn -> attempt_for(c.worker, bad, @v1, "fixture.b") end), @v1)
    work(c.worker, eventually(fn -> attempt_for(c.worker, good, @v1, "fixture.b") end), @v1)
    assert eventually(fn -> summary(c.app, bad)["status"] == "failed" end)
    assert eventually(fn -> summary(c.app, good)["status"] == "completed" end)

    recover = %{
      "command_id" => "recover-v1",
      "bad_build" => "v1",
      "reason" => "v1 corrupts orders"
    }

    assert code(Loom.Client.recover_build(c.ops, recover)) == {409, "bad_build_is_current"}
    assert code(Loom.Client.recover_build(c.app, recover)) == {403, "forbidden"}

    {:ok, _} = Loom.Client.set_worker_build(c.ops, set_command("to-v2", 1, "v2"))

    assert {:ok,
            %{"operation" => "recover_build", "status" => "complete", "results" => [row]} = view} =
             Loom.Client.recover_build(c.ops, recover)

    assert %{
             "workflow_id" => ^bad,
             "step_id" => "a",
             "rerun_steps" => ["a", "b"],
             "status" => "accepted"
           } =
             row

    rewound = row["receipt"]["workflow_id"]
    assert %{"rerun_steps" => ["a", "b"], "reused_steps" => []} = row["receipt"]
    assert {:ok, ^view} = Loom.Client.recover_build(c.ops, recover)
    assert {:ok, ^view} = Loom.Client.bulk_result(c.ops, "recover-v1")

    # The new run is on v2: only v2 workers claim its steps.
    assert %{"worker_build" => "v2"} = summary(c.app, rewound)
    assert eventually(fn -> attempt_for(c.worker, rewound, @v2, "fixture.a") end)
    assert attempt_for(c.worker, rewound, @v1, "fixture.a") == false

    # Named runs: a completed one is outside the default statuses.
    named = Map.merge(recover, %{"command_id" => "named", "workflow_ids" => [good]})

    assert {:ok,
            %{
              "results" => [
                %{"workflow_id" => ^good, "status" => "rejected", "code" => "status_not_selected"}
              ]
            }} =
             Loom.Client.recover_build(c.ops, named)

    both = Map.merge(named, %{"command_id" => "both", "statuses" => ["completed"]})

    assert {:ok, %{"results" => [%{"workflow_id" => ^good, "status" => "accepted"}]}} =
             Loom.Client.recover_build(c.ops, both)
  end

  test "a ramp sends its share of new runs to the candidate build until it is promoted", c do
    {:ok, _} = Loom.Client.set_worker_build(c.ops, set_command("to-v1", 0, "v1"))
    ramp = %{"build" => "v2", "percent" => 50}

    assert code(
             Loom.Client.set_worker_build(
               c.ops,
               ramp_command("same", 1, "v1", %{ramp | "build" => "v1"})
             )
           ) ==
             {422, "ramp_is_current"}

    assert code(
             Loom.Client.set_worker_build(
               c.ops,
               ramp_command("zero", 1, "v1", %{ramp | "percent" => 0})
             )
           ) ==
             {422, "invalid_input"}

    assert {:ok, %{"revision" => 2, "ramp" => %{"build" => "v2", "percent" => 50}}} =
             Loom.Client.set_worker_build(c.ops, ramp_command("ramp", 1, "v1", ramp))

    builds = for n <- 1..40, do: summary(c.app, submit(c.app, "pinned", "r-#{n}"))["worker_build"]
    on_v2 = Enum.count(builds, &(&1 == "v2"))
    assert Enum.all?(builds, &(&1 in ["v1", "v2"])) and on_v2 in 8..32

    # A resubmission is the same run, on the same build.
    again = submit(c.app, "pinned", "r-1")
    assert summary(c.app, again)["worker_build"] == hd(builds)

    assert {:ok,
            %{"current" => "v1", "ramp" => %{"build" => "v2", "completed" => 0, "failed" => 0}}} =
             Loom.Client.worker_build(c.ops)

    # Making the ramp's build current promotes it and ends the ramp.
    {:ok, promoted} = Loom.Client.set_worker_build(c.ops, set_command("promote", 2, "v2"))
    assert %{"current" => "v2", "ramp" => nil} = promoted
    assert summary(c.app, submit(c.app, "pinned", "after"))["worker_build"] == "v2"
  end

  test "a ramp whose runs fail rolls itself back", c do
    {:ok, _} = Loom.Client.set_worker_build(c.ops, set_command("to-v1", 0, "v1"))

    rule = %{
      "build" => "v2",
      "percent" => 99,
      "rollback" => %{"min_runs" => 2, "max_failure_percent" => 50}
    }

    {:ok, _} = Loom.Client.set_worker_build(c.ops, ramp_command("ramp", 1, "v1", rule))

    ramped =
      for n <- 1..6,
          run = submit(c.app, "pinned", "f-#{n}"),
          summary(c.app, run)["worker_build"] == "v2",
          do: run

    assert length(ramped) >= 3
    [first, second, third | _] = ramped

    # A rewind could land on a ramping build again.
    recover = %{"command_id" => "recover-v2", "bad_build" => "v2", "reason" => "v2 fails"}
    assert code(Loom.Client.recover_build(c.ops, recover)) == {409, "bad_build_is_ramping"}

    # One success and one failure: 50% of two runs fails, which rolls back.
    work(c.worker, eventually(fn -> attempt_for(c.worker, third, @v2, "fixture.a") end), @v2)
    work(c.worker, eventually(fn -> attempt_for(c.worker, third, @v2, "fixture.b") end), @v2)
    assert eventually(fn -> summary(c.app, third)["status"] == "completed" end)

    assert {:ok, %{"ramp" => %{"completed" => 1, "failed" => 0}}} =
             Loom.Client.worker_build(c.ops)

    fail(c.worker, eventually(fn -> attempt_for(c.worker, first, @v2, "fixture.a") end), @v2)
    assert eventually(fn -> summary(c.app, first)["status"] == "failed" end)

    assert {:ok,
            %{
              "current" => "v1",
              "ramp" => nil,
              "revision" => 3,
              "actor_id" => "loom",
              "reason" => "rolled back: 1 of 2 ramped runs failed",
              "rolled_back" => %{"build" => "v2", "completed" => 1, "failed" => 1}
            }} = Loom.Client.worker_build(c.ops)

    # Operators hear about it, for the run that tipped it.
    assert_receive {:notified,
                    %{
                      type: :build_rolled_back,
                      workflow_id: ^first,
                      worker_build: %{build: "v2", percent: 99, completed: 1, failed: 1}
                    }},
                   5_000

    # New runs take the current build again; ramped runs keep their pin.
    assert summary(c.app, submit(c.app, "pinned", "after"))["worker_build"] == "v1"
    assert summary(c.app, second)["worker_build"] == "v2"

    assert code(Loom.Client.set_worker_build(c.ops, set_command("late", 2, "v1"))) ==
             {409, "stale_revision"}

    # It finished after the rollback: nothing counts it any more.
    fail(c.worker, eventually(fn -> attempt_for(c.worker, second, @v2, "fixture.a") end), @v2)
    assert eventually(fn -> summary(c.app, second)["status"] == "failed" end)
    assert {:ok, %{"revision" => 3, "ramp" => nil}} = Loom.Client.worker_build(c.ops)
    assert {:ok, %{"status" => "complete"}} = Loom.Client.recover_build(c.ops, recover)
    refute_receive {:notified, _}, 1_500
  end

  test "a ramp whose runs score low over HTTP rolls itself back", c do
    {:ok, _} = Loom.Client.set_worker_build(c.ops, set_command("to-v1", 0, "v1"))

    rule = %{
      "build" => "v2",
      "percent" => 99,
      "rollback" => %{"score" => %{"name" => "quality", "min_scores" => 2, "below" => 0.5}}
    }

    {:ok, %{"ramp" => %{"rollback" => %{"score" => _}}}} =
      Loom.Client.set_worker_build(c.ops, ramp_command("ramp", 1, "v1", rule))

    ramped =
      for n <- 1..6,
          run = submit(c.app, "pinned", "s-#{n}"),
          summary(c.app, run)["worker_build"] == "v2",
          do: run

    [first, second | _] = ramped
    score = %{"score_id" => "e1", "name" => "quality", "value" => 0.1, "comment" => "wrong"}

    assert {:ok, %{"score_id" => "e1", "value" => 0.1}} =
             Loom.Client.score_run(c.app, first, score)

    assert {:ok, %{"ramp" => %{"scores" => %{"count" => 1}}}} = Loom.Client.worker_build(c.ops)
    assert {:ok, _} = Loom.Client.score_run(c.app, second, %{score | "value" => 0.3})

    assert {:ok,
            %{
              "ramp" => nil,
              "rolled_back" => %{"build" => "v2", "scores" => %{"count" => 2}},
              "reason" => reason
            }} =
             Loom.Client.worker_build(c.ops)

    assert reason =~ "average quality score"

    assert_receive {:notified,
                    %{
                      type: :build_rolled_back,
                      workflow_id: ^second,
                      worker_build: %{scores: %{count: 2}}
                    }},
                   5_000

    assert {:ok, %{"scores" => [%{"worker_build" => "v2", "count" => 2, "average" => avg}]}} =
             Loom.Client.score_summary(c.app, name: "quality")

    assert_in_delta avg, 0.2, 1.0e-9

    assert code(
             Loom.Client.score_run(c.app, first, %{score | "score_id" => "e2", "value" => "x"})
           ) ==
             {422, "invalid_input"}
  end

  defp ramp_command(id, revision, current, ramp),
    do: Map.put(set_command(id, revision, current), "ramp", ramp)

  defp set_command(id, revision, current),
    do: %{
      "command_id" => id,
      "expected_revision" => revision,
      "current" => current,
      "reason" => "deploy"
    }

  defp summary(app, run) do
    {:ok, %{"workflows" => rows}} = Loom.Client.list(app)
    Enum.find(rows, &(&1["workflow_id"] == run))
  end

  # Claim, start and complete one attempt as a worker of a build.
  defp work(worker, attempt, placement) do
    id = identity(attempt, "claim-#{attempt["attempt_id"]}", placement)
    {:ok, _} = W.claim(worker, id)
    core = Map.take(id, ["workflow_id", "attempt_id", "claim_id"])
    {:ok, _} = W.start(worker, core)

    {:ok, _} =
      W.complete(
        worker,
        Map.merge(core, %{"outcome" => "completed", "output" => %{}, "receipt_ref" => "r"})
      )
  end

  defp fail(worker, attempt, placement) do
    id = identity(attempt, "claim-#{attempt["attempt_id"]}", placement)
    {:ok, _} = W.claim(worker, id)
    core = Map.take(id, ["workflow_id", "attempt_id", "claim_id"])
    {:ok, _} = W.start(worker, core)

    {:ok, _} =
      W.complete(
        worker,
        Map.merge(core, %{
          "outcome" => "failed",
          "output" => %{"reason" => "bug"},
          "retryable" => false,
          "receipt_ref" => "r"
        })
      )
  end

  defp attempt_for(worker, run, placement, operation) do
    case W.discover(worker, Map.merge(filters(), placement)) do
      {:ok, %{"attempts" => attempts}} ->
        Enum.find(attempts, false, &(&1["workflow_id"] == run and &1["operation"] == operation))

      _ ->
        false
    end
  end

  defp identity(attempt, claim, placement),
    do:
      Map.take(attempt, ["workflow_id", "attempt_id"])
      |> Map.put("claim_id", claim)
      |> Map.merge(placement)

  defp submit(app, workflow, command) do
    {:ok, %{"workflow_id" => id}} =
      Loom.Client.submit(app, %{
        "command_id" => command,
        "host_run_id" => command,
        "workflow" => workflow,
        "version" => "1",
        "input" => %{}
      })

    id
  end

  defp filters,
    do: %{
      "operations" => [
        %{"operation" => "fixture.a", "version" => "1"},
        %{"operation" => "fixture.b", "version" => "1"}
      ]
    }

  defp code({:error, %{status: status, response: %{"error" => %{"code" => code}}}}),
    do: {status, code}

  defp code(other), do: other

  defp principal(roles, workflows),
    do: %{
      scope: @scope,
      context: %{
        schema_version: 1,
        scope: @scope,
        actor: %{id: Enum.join(Enum.map(roles, &to_string/1)), authority_ref: "grant"}
      },
      roles: roles,
      workflows: workflows
    }

  defp eventually(fun, tries \\ 100) do
    case fun.() do
      false when tries > 0 ->
        Process.sleep(50)
        eventually(fun, tries - 1)

      false ->
        flunk("condition not met")

      value ->
        value
    end
  end
end
