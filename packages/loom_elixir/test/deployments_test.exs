# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomDeploymentsTest do
  # Versions and operations deployed to a running instance (Loom.Deployments, ADR 0014).
  use ExUnit.Case, async: false
  alias Loom.{Deployments, Workflow}

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(action, %{actor: %{id: "app"}}, _, _)
        when action in [:manage_deployments, :observe_deployments],
        do: :deny

    def authorize(_, _, _, _), do: :allow
  end

  defmodule Host do
    @behaviour Loom.Operation
    def execute(envelope, _), do: Loom.Operation.result(envelope, :completed, %{})
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "deployments"},
    actor: %{id: "ops", authority_ref: "grant"}
  }
  @remote %{
    module: Host,
    options: %{},
    effect: :idempotent_mutation,
    dispatch: :remote,
    journaled: true
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{{"host.op", "1"} => %{module: Host, options: %{}, effect: :read_only}}}
      )

    %{i: i}
  end

  defp workflow(name, version, operation, duration \\ 60_000) do
    Workflow.new(name,
      definition_version: version,
      policy_version: "1",
      limits: %{
        max_steps: 2,
        max_attempts: 2,
        max_duration_ms: duration,
        max_output_bytes: 4096,
        max_cost_microunits: 0
      }
    )
    |> Workflow.operation("call", operation, "1")
  end

  defp deploy(i, source, workflows, options \\ []),
    do:
      Deployments.deploy(
        i,
        @context,
        source,
        workflows,
        Keyword.put_new(options, :default, @remote)
      )

  defp names(rows), do: Enum.map(rows, &{&1.name, &1.version})

  defp problems({:error, %{code: :deployment_refused, problems: problems}}),
    do: Enum.map(problems, & &1.problem)

  defp submit(i, definition, id),
    do: Loom.submit(i, @context, Workflow.submission(definition, id, id, %{}))

  test "a version is deployed once, runs, and never changes", %{i: i} do
    v1 = workflow("research", "1", "agent.ask")
    assert {:error, _} = submit(i, v1, "early")

    assert {:ok, %{dry_run: true, deployed: [_], operations: [_]}} =
             deploy(i, "api", [v1], dry_run: true)

    assert Deployments.active(i) == %{}

    assert {:ok, %{revision: 1, deployed: [%{definition_digest: digest}], operations: [op]}} =
             deploy(i, "api", [v1])

    assert %{operation: "agent.ask", version: "1", runs_on: :workers, journaled: true} = op
    assert {:ok, ^digest} = Workflow.digest(v1)
    assert {:ok, %{workflow_id: _}} = submit(i, v1, "run")

    # The same content again is no change, however often.
    assert {:ok, %{revision: 1, deployed: [], unchanged: [_], operations: []}} =
             deploy(i, "api", [v1])

    changed = workflow("research", "1", "agent.ask", 61_000)
    assert problems(deploy(i, "api", [changed])) == [:version_changed]

    # Not even after it was retired. Redeploying what it was brings it back.
    assert {:ok, %{retired: [_], revision: 2}} =
             Deployments.retire(i, @context, "api", [{"research", "1"}])

    assert Deployments.fetch(i, {"research", "1"}) == :error
    assert problems(deploy(i, "api", [changed])) == [:version_changed]
    assert {:ok, %{deployed: [_], revision: 3}} = deploy(i, "api", [v1])
    assert Deployments.fetch(i, {"research", "1"}) == {:ok, v1}

    # A development server may let it change.
    assert {:ok, %{deployed: [_]}} = deploy(i, "api", [changed], overwrite: true)
    assert Deployments.fetch(i, {"research", "1"}) == {:ok, changed}
  end

  test "a refused deployment changes nothing and names every problem", %{i: i} do
    {:ok, _} = deploy(i, "api", [workflow("a", "1", "agent.ask")])
    before = Deployments.list(i, @context)

    result =
      deploy(
        i,
        "api",
        [
          workflow("new", "1", "agent.new"),
          workflow("a", "1", "agent.ask", 61_000),
          workflow("twice", "1", "agent.ask"),
          workflow("twice", "1", "agent.ask")
        ],
        operations: %{
          {"agent.ask", "1"} => %{@remote | effect: :billable},
          {"host.op", "1"} => @remote
        }
      )

    assert Enum.sort(problems(result)) ==
             [:configured_by_host, :duplicate_version, :operation_changed, :version_changed]

    assert {:error, %{problems: list}} = result
    assert %{fields: [:effect]} = Enum.find(list, &(&1.problem == :operation_changed))

    # Without a default, an unknown operation is a problem of the definition.
    assert {:error, %{problems: [%{problem: :invalid_definition, name: "new"}]}} =
             Deployments.deploy(i, @context, "api", [workflow("new", "1", "agent.new")])

    assert Deployments.list(i, @context) == before
    assert {:error, _} = submit(i, workflow("new", "1", "agent.new"), "none")
  end

  test "a deployment holds data only", %{i: i} do
    local = %{module: Host, options: %{}, effect: :read_only}
    with_code = Map.put(@remote, :recovery, fn -> :retry end)

    for entry <- [local, with_code, %{local | module: :os}, %{}, nil] do
      assert {:error, %{code: :invalid_request}} =
               deploy(i, "api", [], operations: %{{"x", "1"} => entry})
    end

    http = Loom.HTTP.operation(base_url: "https://example.com", allow: [{"GET", "/**"}])

    assert {:ok, %{operations: [row]}} =
             deploy(i, "api", [], operations: %{{"http.x", "1"} => http})

    assert %{runs_on: :server, effect: :read_only} = row
    refute inspect(Deployments.list(i, @context)) =~ "example.com"

    # An address may change; what runs rely on may not.
    moved = Loom.HTTP.operation(base_url: "https://example.org", allow: [{"GET", "/**"}])

    assert {:ok, %{operations: [_]}} =
             deploy(i, "api", [], operations: %{{"http.x", "1"} => moved})

    mutates = Loom.HTTP.operation(base_url: "https://example.org", allow: [{"POST", "/**"}])

    assert problems(deploy(i, "api", [], operations: %{{"http.x", "1"} => mutates})) ==
             [:operation_changed]
  end

  test "each source holds its own versions", %{i: i} do
    [a, b, c] = for n <- ~w(a b c), do: workflow(n, "1", "agent.ask")
    {:ok, _} = deploy(i, "folder", [a, b], replace: true)
    {:ok, _} = deploy(i, "api", [b, c])

    # The folder no longer has a and b; the API still holds b.
    assert {:ok, %{retired: retired}} = deploy(i, "folder", [], replace: true)
    assert names(retired) == [{"a", "1"}]
    assert Enum.sort(Map.keys(Deployments.active(i))) == [{"b", "1"}, {"c", "1"}]

    {:ok, _} = deploy(i, "folder", [c], replace: true)
    refused = Deployments.retire(i, @context, "api", [{"c", "1"}, {"b", "1"}, {"z", "1"}])
    assert Enum.sort(problems(refused)) == [:held_by_other_source, :not_deployed]
    assert Map.has_key?(Deployments.active(i), {"b", "1"})

    assert {:ok, list} = Deployments.list(i, @context)
    assert names(list.workflows) == [{"b", "1"}, {"c", "1"}]
    assert [%{name: "a", sources: [], retired_at_unix_ms: at}] = list.retired
    assert is_integer(at)
    assert {:ok, %{definition: ^a, sources: []}} = Deployments.get(i, @context, "a", "1")
    assert {:error, %{code: :not_found}} = Deployments.get(i, @context, "a", "2")
  end

  test "an operation stays until it is removed, which an active version prevents", %{i: i} do
    v1 = workflow("research", "1", "agent.ask")
    {:ok, _} = deploy(i, "api", [v1])
    operations = [{"agent.ask", "1"}]

    assert {:error, %{problems: [%{problem: :operation_in_use, workflow: "research"}]}} =
             Deployments.retire(i, @context, "api", [], operations: operations)

    {:ok, _} = Deployments.retire(i, @context, "api", [{"research", "1"}])
    assert {:ok, _} = submit(i, v1, "still-known")
    # Retiring again is no change.
    assert {:ok, %{retired: []}} = Deployments.retire(i, @context, "api", [{"research", "1"}])
    {:ok, _} = Deployments.retire(i, @context, "api", [], operations: operations)
    assert {:error, _} = submit(i, v1, "unknown")
  end

  test "operations are found in undo, loops, failure handlers and nested definitions", %{i: i} do
    inner = workflow("inner", "1", "op.child")

    definition =
      workflow("outer", "1", "op.step")
      |> Map.put(:on_failure, workflow("handler", "1", "op.handler"))
      |> Workflow.child("nested", inner, %{})

    assert Deployments.operations(definition) ==
             [{"op.child", "1"}, {"op.handler", "1"}, {"op.step", "1"}]

    assert {:ok, %{operations: added}} = deploy(i, "api", [definition])
    assert length(added) == 3

    phase = &%{operation: &1, operation_version: "1", input: %{}}
    [step] = workflow("x", "1", "op.saga").steps

    everything = %{
      steps: [
        Map.put(step, :compensate, phase.("op.undo")),
        %{kind: :loop, generate: phase.("op.generate"), verify: phase.("op.verify")},
        %{kind: :map, definition: inner},
        Map.put(step, :spawn, %{definitions: [%{definition: workflow("s", "1", "op.spawned")}]})
      ]
    }

    assert Enum.map(Deployments.operations(everything), &elem(&1, 0)) ==
             ~w(op.child op.generate op.saga op.spawned op.undo op.verify)
  end

  test "the policy decides who deploys and who looks", %{i: i} do
    app = put_in(@context.actor.id, "app")
    w = workflow("research", "1", "agent.ask")

    for result <- [
          Deployments.deploy(i, app, "api", [w], default: @remote),
          Deployments.retire(i, app, "api", [{"research", "1"}]),
          Deployments.list(i, app),
          Deployments.get(i, app, "research", "1")
        ],
        do: assert({:error, %{code: :forbidden}} = result)
  end
end
