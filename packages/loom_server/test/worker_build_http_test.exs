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

  @scope %{application: "app", tenant: "tenant", resource: "runs"}
  @limits %{
    max_steps: 4,
    max_attempts: 1,
    max_duration_ms: 60_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    entry = %{module: Local, options: %{}, effect: :idempotent_mutation, dispatch: :remote}

    start_supervised!(
      {Loom,
       id: "worker-build-http-#{System.unique_integer([:positive])}",
       name: __MODULE__.Instance,
       storage: Loom.ServerTestStorage.storage(),
       remote: %{max_outstanding: 16, recovery: :explicit},
       authorization: %{module: Policy, options: %{}},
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
