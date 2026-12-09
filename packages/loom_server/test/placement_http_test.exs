# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.PlacementHttpTest do
  # Worker labels (required and preferred) and sticky placement of a run's steps
  # on the worker instance that ran its previous step.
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
       id: "placement-http-#{System.unique_integer([:positive])}",
       name: __MODULE__.Instance,
       storage: Loom.ServerTestStorage.storage(),
       remote: %{max_outstanding: 16, recovery: :explicit},
       authorization: %{module: Policy, options: %{}},
       operations: %{{"fixture.a", "1"} => entry, {"fixture.b", "1"} => entry}}
    )

    gpu =
      Loom.Workflow.new("gpu", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("a", "fixture.a", "1",
        placement: %{require: %{"gpu" => "a100"}, prefer: %{"zone" => "eu-1"}}
      )

    plain =
      Loom.Workflow.new("plain", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("a", "fixture.a", "1")

    two = fn name, sticky ->
      Loom.Workflow.new(name,
        definition_version: "1",
        policy_version: "1",
        limits: @limits,
        sticky: sticky
      )
      |> Loom.Workflow.operation("a", "fixture.a", "1")
      |> Loom.Workflow.operation("b", "fixture.b", "1", dependencies: ["a"])
    end

    definitions = %{
      {"gpu", "1"} => gpu,
      {"plain", "1"} => plain,
      {"hard", "1"} => two.("hard", :hard),
      {"soft", "1"} => two.("soft", :soft)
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
             "worker" -> {:ok, principal([:worker], Map.keys(definitions))}
             _ -> :error
           end
         ]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"
    %{app: %{url: url, token: "app"}, worker: %{url: url, token: "worker"}}
  end

  test "required labels hide and refuse attempts; preferred labels sort first", c do
    plain = submit(c.app, "plain", "p1")
    gpu = submit(c.app, "gpu", "g1")

    cpu = %{"labels" => %{"gpu" => "none"}, "worker_instance" => "cpu-1"}
    a100 = %{"labels" => %{"gpu" => "a100", "zone" => "eu-1"}, "worker_instance" => "gpu-1"}

    seen = eventually(fn -> discovered(c.worker, a100, 2) end)
    # The gpu run prefers this worker's zone, so it comes first despite arriving later.
    assert Enum.map(seen, & &1["workflow_id"]) == [gpu, plain]

    assert [%{"workflow_id" => ^plain}] = eventually(fn -> discovered(c.worker, cpu, 1) end)
    gpu_attempt = Enum.find(seen, &(&1["workflow_id"] == gpu))

    assert code(W.claim(c.worker, identity(gpu_attempt, "cpu-claim", cpu))) ==
             {409, "placement_mismatch"}

    assert {:ok, _} = W.claim(c.worker, identity(gpu_attempt, "gpu-claim", a100))

    assert code(W.discover(c.worker, Map.put(filters(), "labels", %{"bad" => 1}))) ==
             {422, "invalid_request"}
  end

  test "a run's pending list shows a worker only the attempts it may claim", c do
    gpu = submit(c.app, "gpu", "g2")
    cpu = %{"labels" => %{"gpu" => "none"}, "worker_instance" => "cpu-1"}
    a100 = %{"labels" => %{"gpu" => "a100"}, "worker_instance" => "gpu-1"}
    pending = fn placement -> W.pending(c.worker, Map.put(placement, "workflow_id", gpu)) end

    assert [%{"operation" => "fixture.a"}] =
             eventually(fn ->
               case pending.(a100) do
                 {:ok, %{"attempts" => [_] = attempts}} -> attempts
                 _ -> false
               end
             end)

    assert {:ok, %{"attempts" => []}} = pending.(cpu)
    assert {:ok, %{"attempts" => []}} = pending.(%{})
    assert code(pending.(%{"labels" => %{"bad" => 1}})) == {422, "invalid_request"}
  end

  test "hard sticky binds a run's next step to the worker instance that ran the last", c do
    run = submit(c.app, "hard", "h1")
    w1 = %{"worker_instance" => "w1"}
    w2 = %{"worker_instance" => "w2"}

    work(c.worker, run, w1)
    second = eventually(fn -> attempt_for(c.worker, run, w1, "fixture.b") end)

    assert attempt_for(c.worker, run, w2, "fixture.b") == false

    assert code(W.claim(c.worker, identity(second, "w2-claim", w2))) ==
             {409, "placement_mismatch"}

    assert {:ok, _} = W.claim(c.worker, identity(second, "w1-claim", w1))
  end

  test "soft sticky lets another worker take the step after the grace period", c do
    run = submit(c.app, "soft", "s1")
    w1 = %{"worker_instance" => "w1"}
    w2 = %{"worker_instance" => "w2"}

    work(c.worker, run, w1)
    _ = eventually(fn -> attempt_for(c.worker, run, w1, "fixture.b") end)
    assert attempt_for(c.worker, run, w2, "fixture.b") == false
    second = eventually(fn -> attempt_for(c.worker, run, w2, "fixture.b") end, 140)
    assert {:ok, _} = W.claim(c.worker, identity(second, "w2-claim", w2))
  end

  # Claim, start and complete the run's first step as one worker instance.
  defp work(worker, run, placement) do
    attempt = eventually(fn -> attempt_for(worker, run, placement, "fixture.a") end)
    id = identity(attempt, "first-#{run}", placement)
    {:ok, _} = W.claim(worker, id)
    core = Map.take(id, ["workflow_id", "attempt_id", "claim_id"])
    {:ok, _} = W.start(worker, core)

    {:ok, _} =
      W.complete(
        worker,
        Map.merge(core, %{"outcome" => "completed", "output" => %{}, "receipt_ref" => "r-#{run}"})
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

  defp discovered(worker, placement, n) do
    case W.discover(worker, Map.merge(filters(), placement)) do
      {:ok, %{"attempts" => attempts}} when length(attempts) >= n -> attempts
      _ -> false
    end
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
