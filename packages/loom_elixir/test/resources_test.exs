# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.ResourcesTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(action, _, resource, %{table: t}) do
      if :ets.member(t, {:deny, action}) or
           :ets.member(t, {:deny, action, resource[:workflow_id]}) or
           :ets.member(t, {:deny, action, resource[:registry_id]}) or
           :ets.member(t, {:deny, action, resource[:sandbox_id]}), do: :deny, else: :allow
    end
  end

  defmodule Provider do
    @behaviour Loom.ServiceResources
    def snapshot(_, %{table: t, owner: owner}) do
      case :ets.lookup(t, :mode) do
        [{_, :crash}] ->
          raise "private callback failure"

        [{_, :pause}] ->
          send(owner, {:provider, self()})

          receive do
            :continue -> :ok
          end

        [{_, :hang}] ->
          send(owner, {:provider, self()})

          receive do
            :never -> :ok
          end

        _ ->
          :ok
      end

      [{:snapshot, s}] = :ets.lookup(t, :snapshot)
      {:ok, s}
    end
  end

  defmodule Operation do
    def execute(e, _), do: Loom.Operation.result(e, :completed, %{})
  end

  setup do
    t = :ets.new(:resources, [:public, :set])

    c = %{
      schema_version: 1,
      scope: %{application: "app", tenant: "tenant", resource: "workspace"},
      actor: %{id: "user", authority_ref: "grant"}
    }

    options = [
      id: unique(),
      storage: Loom.PostgresTestStorage.storage(),
      authorization: %{module: Policy, options: %{table: t}},
      service_resources: %{module: Provider, options: %{table: t, owner: self()}},
      operations: %{
        {"fixture.draft", "1"} => %{module: Operation, options: %{}, effect: :read_only}
      }
    ]

    i = start_supervised!({Loom, options})
    at = System.system_time(:millisecond)

    s = %{
      schema_version: 1,
      observed_at_unix_ms: at,
      services: [%{scope: c.scope, application_name: "Support", environment: "Production"}],
      workflows: [],
      sandboxes: []
    }

    :ets.insert(t, {:snapshot, s})
    %{i: i, c: c, t: t, s: s, at: at, options: options}
  end

  defp unique, do: Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

  defp definition do
    d = Loom.Testing.fixture()
    %{d | steps: [hd(d.steps)]}
  end

  defp run(t, c \\ nil, d \\ nil) do
    {:ok, %{workflow_id: id}} =
      Loom.submit(
        t.i,
        c || t.c,
        Loom.Workflow.submission(d || definition(), unique(), unique(), %{})
      )

    {:ok, r} = Loom.Testing.await_status(t.i, c || t.c, id, :completed)
    r
  end

  defp registry(t, ids) do
    d = definition()
    {:ok, digest} = Loom.Workflow.digest(d)

    %{
      scope: t.c.scope,
      registry_id: "support",
      name: d.name,
      definition_version: d.definition_version,
      policy_version: d.policy_version,
      definition_digest: digest,
      observed_at_unix_ms: t.at,
      operations: [%{name: "fixture.draft", version: "1"}],
      policy_refs: [],
      input_schema: %{"type" => "object"},
      run_ids: ids
    }
  end

  defp sandbox(t, r) do
    [step] = r.steps
    [a] = step.attempts

    %{
      scope: t.c.scope,
      provider: "airlock-fixture",
      sandbox_id: "box",
      workflow_id: r.workflow_id,
      step_id: step.id,
      attempt_id: a.attempt_id,
      state: :stopped,
      cleanup: :requested,
      observed_at_unix_ms: t.at
    }
  end

  defp report(t, changes), do: :ets.insert(t.t, {:snapshot, Map.merge(t.s, changes)})

  test "scope and instance isolation apply to every resource and linked target", t do
    own = run(t)

    foreign_runs =
      for key <- [:application, :tenant, :resource],
          do: run(t, put_in(t.c, [:scope, key], "foreign"))

    r = registry(t, Enum.map([own | foreign_runs], & &1.workflow_id))
    s = sandbox(t, own)

    foreign_rows =
      for key <- [:application, :tenant, :resource], do: put_in(r, [:scope, key], "foreign")

    report(t, %{workflows: [r | foreign_rows], sandboxes: [s]})
    assert {:ok, page} = Loom.resources(t.i, t.c)
    assert [%{runs: [%{workflow_id: id}]}] = page.workflows
    assert id == own.workflow_id
    assert [%{sandbox_id: "box", state: :stopped, cleanup: :requested}] = page.sandboxes

    for key <- [:application, :tenant, :resource] do
      c = put_in(t.c, [:scope, key], "foreign")
      assert {:ok, p} = Loom.resources(t.i, c)
      assert p.services == [] and p.sandboxes == []
      assert [%{runs: [_]}] = p.workflows
    end

    other = start_supervised!({Loom, Keyword.put(t.options, :id, unique())})
    assert {:ok, %{workflows: [%{runs: []}], sandboxes: []}} = Loom.resources(other, t.c)
  end

  test "workflow presentation metadata is bounded and linked activity uses native creation time",
       t do
    own = run(t)

    registered =
      Map.merge(registry(t, [own.workflow_id]), %{
        description: "Draft and review a brief.",
        step_count: 1,
        gate_count: 0
      })

    report(t, %{workflows: [registered]})
    assert {:ok, %{workflows: [workflow]}} = Loom.resources(t.i, t.c)
    assert workflow.description == registered.description
    assert workflow.step_count == 1 and workflow.gate_count == 0
    assert [%{created_at_unix_ms: at}] = workflow.runs
    assert at == own.created_at_unix_ms

    for changes <- [
          %{description: String.duplicate("x", 2049)},
          %{step_count: -1},
          %{gate_count: 257}
        ] do
      report(t, %{workflows: [Map.merge(registered, changes)]})
      assert {:ok, %{workflows: [], status: :invalid_response}} = Loom.resources(t.i, t.c)
    end
  end

  test "links require the exact definition digest and exact native attempt", t do
    own = run(t)
    changed = run(t, nil, put_in(definition(), [:limits, :max_duration_ms], 123_456))
    r = registry(t, [own.workflow_id, changed.workflow_id, "missing"])
    s = sandbox(t, own)

    report(t, %{
      workflows: [r],
      sandboxes: [
        s,
        %{s | sandbox_id: "wrong-step", step_id: "missing"},
        %{s | sandbox_id: "wrong-attempt", attempt_id: "missing"}
      ]
    })

    assert {:ok, %{workflows: [%{runs: [linked]}], sandboxes: [%{sandbox_id: "box"}]}} =
             Loom.resources(t.i, t.c)

    assert linked.workflow_id == own.workflow_id
    :ets.insert(t.t, {{:deny, :read, own.workflow_id}, true})
    assert {:ok, %{workflows: [%{runs: []}], sandboxes: []}} = Loom.resources(t.i, t.c)
  end

  test "resource policies hide metadata and collection denial prevents provider access", t do
    own = run(t)
    report(t, %{workflows: [registry(t, [own.workflow_id])], sandboxes: [sandbox(t, own)]})

    for action <- [:observe_service, :observe_workflow_definition, :observe_sandbox],
        do: :ets.insert(t.t, {{:deny, action}, true})

    assert {:ok, %{services: [], workflows: [], sandboxes: []}} = Loom.resources(t.i, t.c)
    :ets.insert(t.t, {{:deny, :observe_resources}, true})
    :ets.insert(t.t, {:mode, :hang})
    assert {:error, %{code: :forbidden}} = Loom.resources(t.i, t.c)
    refute_receive {:provider, _}, 20
  end

  test "stale, missing and future observations never claim current state or cleanup", t do
    own = run(t)
    s = Map.merge(sandbox(t, own), %{cpu_millicores: 1250, memory_bytes: 268_435_456})
    report(t, %{sandboxes: [s]})
    assert {:ok, %{sandboxes: [current]}} = Loom.resources(t.i, t.c)
    assert current.cpu_millicores == 1250 and current.memory_bytes == 268_435_456

    for {timestamp, expected} <- [
          {t.at - 60_000, :stale},
          {t.at + 60_000, :clock_skew},
          {nil, :unknown}
        ] do
      row =
        if timestamp,
          do: %{s | observed_at_unix_ms: timestamp},
          else: Map.delete(s, :observed_at_unix_ms)

      report(t, %{sandboxes: [row]})
      assert {:ok, %{sandboxes: [observed]}} = Loom.resources(t.i, t.c)
      refute Map.has_key?(observed, :cpu_millicores)
      refute Map.has_key?(observed, :memory_bytes)
      assert observed.freshness == expected
      assert observed.state == :unknown and observed.cleanup == :unknown
      assert observed.reported_state == :stopped and observed.reported_cleanup == :requested
    end

    report(t, %{sandboxes: [s], observed_at_unix_ms: t.at - 60_000})
    assert {:ok, %{freshness: :stale, sandboxes: [%{state: :unknown}]}} = Loom.resources(t.i, t.c)
  end

  test "invalid, duplicate and oversized reports fail closed", t do
    r = registry(t, [])
    s = sandbox(t, run(t))

    for {field, value} <- [
          cpu_millicores: -1,
          memory_bytes: 9_007_199_254_740_992,
          cpu_millicores: 1.5,
          display_name: String.duplicate("x", 257)
        ] do
      report(t, %{sandboxes: [Map.put(s, field, value)]})
      assert {:ok, %{status: :invalid_response, sandboxes: []}} = Loom.resources(t.i, t.c)
    end

    for changes <- [
          %{workflows: [r, r]},
          %{workflows: [Map.put(r, :secret, "private")]},
          %{services: t.s.services ++ t.s.services},
          %{workflows: [%{r | run_ids: ["a", "a"]}]},
          %{workflows: [Map.put(r, :input_schema, String.duplicate("x", 66_000))]},
          %{workflows: for(n <- 1..33, do: %{r | registry_id: "r#{n}", run_ids: ["a"]})}
        ] do
      report(t, changes)

      assert {:ok, %{status: :invalid_response, workflows: [], sandboxes: [], services: []}} =
               Loom.resources(t.i, t.c)
    end

    assert {:error, %{code: :invalid_input}} = Loom.resources(t.i, %{})
  end

  test "provider failures are bounded and collection authority is rechecked", t do
    :ets.insert(t.t, {:mode, :crash})
    assert {:ok, %{status: :unavailable}} = Loom.resources(t.i, t.c)
    :ets.insert(t.t, {:mode, :hang})
    assert {:ok, %{status: :unavailable}} = Loom.resources(t.i, t.c)
    assert_receive {:provider, worker}
    refute Process.alive?(worker)
    :ets.insert(t.t, {:mode, :pause})
    task = Task.async(fn -> Loom.resources(t.i, t.c) end)
    assert_receive {:provider, worker}
    :ets.insert(t.t, {{:deny, :observe_resources}, true})
    send(worker, :continue)
    assert {:error, %{code: :forbidden}} = Task.await(task)
  end

  test "hosts without a provider explicitly report not configured", t do
    i =
      start_supervised!(
        {Loom, t.options |> Keyword.delete(:service_resources) |> Keyword.put(:id, unique())}
      )

    assert {:ok, %{status: :not_configured, services: [], workflows: [], sandboxes: []}} =
             Loom.resources(i, t.c)
  end
end
