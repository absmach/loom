# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.PoolTest do
  use ExUnit.Case, async: false
  alias Loom.Client.{Pools, Worker}

  defmodule Policy do
    def authorize(action, context, _, %{table: t}),
      do: if(:ets.member(t, {context.actor.id, action}), do: :deny, else: :allow)
  end

  defmodule Never do
    def execute(_, _), do: raise("remote only")
  end

  setup do
    table = :ets.new(:pool_policy, [:public])
    fixture = Loom.Testing.fixture()
    fixture = %{fixture | name: "pool", steps: [hd(fixture.steps)]}

    options = [
      id: "pool-#{System.unique_integer([:positive])}",
      name: __MODULE__.Instance,
      storage: Loom.ServerTestStorage.storage(),
      remote: %{max_outstanding: 64, recovery: :reattach},
      authorization: %{module: Policy, options: %{table: table}},
      operations: %{
        {"fixture.draft", "1"} => %{
          module: Never,
          options: %{},
          effect: :idempotent_mutation,
          dispatch: :remote,
          pool: "generation"
        }
      }
    ]

    start_supervised!({Loom, options})

    server =
      start_supervised!(
        {Loom.Server,
         [
           instance: __MODULE__.Instance,
           workflows: %{{"pool", "1"} => fixture},
           http: [port: 0],
           authenticate: fn token ->
             [role, tenant] = String.split(token, ":")

             {:ok,
              %{
                context: context(role, tenant),
                workflows: [{"pool", "1"}],
                roles: [%{"op" => :operator, "app" => :application, "worker" => :worker}[role]]
              }}
           end
         ]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    client = %{url: "http://127.0.0.1:#{port}", token: "op:a"}

    config = %{
      "pool" => "generation",
      "command_id" => "configure",
      "expected_revision" => 0,
      "limit" => 1,
      "application_limit" => 1,
      "account_limit" => 1,
      "rate_limit" => 1000,
      "window_ms" => 60_000,
      "accounts" => [
        %{"application" => "test", "tenant" => "a", "weight" => 1},
        %{"application" => "test", "tenant" => "b", "weight" => 3}
      ]
    }

    assert {:ok, _} = Pools.configure(client, config)
    %{client: client, config: config, table: table, options: options}
  end

  test "weighted fair concurrent claims, saturation and exact replay", c do
    assert {:ok, _} =
             Pools.configure(c.client, %{
               c.config
               | "command_id" => "warmup",
                 "expected_revision" => 1,
                 "limit" => 0
             })

    queued = for tenant <- ["a", "b"], n <- 1..16, do: submit(c, tenant, n)

    for {tenant, cmd} <- queued,
        do: assert({:error, %{status: 429}} = Worker.claim(worker(c, tenant), cmd))

    assert {:ok, _} =
             Pools.configure(c.client, %{
               c.config
               | "command_id" => "serve",
                 "expected_revision" => 2
             })

    grants =
      Enum.reduce(1..16, {queued, []}, fn _, {queue, grants} ->
        replies =
          Task.async_stream(
            queue,
            fn {tenant, cmd} -> {tenant, cmd, Worker.claim(worker(c, tenant), cmd)} end,
            max_concurrency: 4
          )
          |> Enum.to_list()

        accepted = for {:ok, {tenant, cmd, {:ok, reply}}} <- replies, do: {tenant, cmd, reply}
        assert [{tenant, cmd, reply}] = accepted
        assert {:ok, ^reply} = Worker.claim(worker(c, tenant), cmd)
        assert {:ok, _} = Worker.start(worker(c, tenant), cmd)
        finish(c, tenant, cmd)
        {List.delete(queue, {tenant, cmd}), grants ++ [tenant]}
      end)
      |> elem(1)

    assert Enum.frequencies(grants) == %{"a" => 4, "b" => 12}
    assert Enum.all?(Enum.chunk_every(grants, 4), &(Enum.count(&1, fn x -> x == "a" end) == 1))
  end

  test "runtime authority checks the originating application's current execution grant", c do
    {tenant, cmd} = submit(c, "a", 1)
    assert {:ok, _} = Worker.claim(worker(c, tenant), cmd)
    assert {:ok, _} = Worker.start(worker(c, tenant), cmd)
    binding = Map.put(cmd, "session_id", "authority-session")
    assert {:ok, _} = Worker.runtime_prepare(worker(c, tenant), binding)
    assert {:ok, _} = Worker.runtime_bound(worker(c, tenant), binding)
    assert {:ok, %{"allowed" => true}} = Worker.runtime_status(worker(c, tenant), cmd)

    :ets.insert(c.table, {{"app:a", :execute}, true})
    assert {:error, %{status: 403}} = Worker.runtime_status(worker(c, tenant), cmd)
    assert {:ok, _} = Worker.status(worker(c, tenant), cmd)
    :ets.delete(c.table, {"app:a", :execute})

    assert {:ok,
            %{"allowed" => true, "runtime_session" => %{"session_id" => "authority-session"}}} =
             Worker.runtime_status(worker(c, tenant), cmd)

    :ets.insert(c.table, {{"app:a", :execute}, true})

    assert {:ok, %{"runtime_session" => %{"state" => "stopped"}}} =
             Worker.runtime_stopped(
               worker(c, tenant),
               Map.put(binding, "receipt_ref", "confirmed-stop")
             )
  end

  test "session holds capacity after completion until authorized stopped receipt", c do
    {tenant, cmd} = submit(c, "a", 1)
    assert {:ok, _} = Worker.claim(worker(c, tenant), cmd)
    assert {:ok, _} = Worker.start(worker(c, tenant), cmd)
    binding = Map.put(cmd, "session_id", "session-one")
    assert {:ok, _} = Worker.runtime_prepare(worker(c, tenant), binding)
    assert {:ok, _} = Worker.runtime_bound(worker(c, tenant), binding)
    finish(c, tenant, cmd)
    {_, next} = submit(c, "b", 1)
    assert {:error, %{status: 429}} = Worker.claim(worker(c, "b"), next)
    :ets.insert(c.table, {{"worker:a", :runtime_stopped}, true})
    stop = Map.put(binding, "receipt_ref", "verified-stop")
    assert {:error, %{status: 403}} = Worker.runtime_stopped(worker(c, "a"), stop)
    :ets.delete(c.table, {"worker:a", :runtime_stopped})
    assert {:ok, receipt} = Worker.runtime_stopped(worker(c, "a"), stop)
    assert {:ok, ^receipt} = Worker.runtime_stopped(worker(c, "a"), stop)
    assert {:ok, _} = Worker.claim(worker(c, "b"), next)
    assert {:ok, _} = Worker.start(worker(c, "b"), next)

    assert {:error, %{status: 409}} =
             Worker.runtime_prepare(worker(c, "b"), Map.put(next, "session_id", "session-one"))

    assert {:error, _} = Worker.runtime_bound(worker(c, "a"), binding)
  end

  test "operator configuration drains; historical replay cannot restore limits", c do
    assert {:error, %{status: 403}} =
             Pools.get(%{c.client | token: "app:a"}, %{"pool" => "generation"})

    assert {:error, %{status: 403}} = Pools.get(worker(c, "a"), %{"pool" => "generation"})
    paused = %{c.config | "command_id" => "pause", "expected_revision" => 1, "limit" => 0}
    assert {:ok, %{"revision" => 2}} = Pools.configure(c.client, paused)
    assert {:ok, %{"revision" => 1}} = Pools.configure(c.client, c.config)
    assert {:ok, %{"limit" => 0}} = Pools.get(c.client, %{"pool" => "generation"})

    assert {:error, %{status: 409}} =
             Pools.configure(c.client, %{paused | "command_id" => "stale"})

    {_, cmd} = submit(c, "a", 1)
    assert {:error, %{status: 429}} = Worker.claim(worker(c, "a"), cmd)
    :ets.insert(c.table, {{"op:a", :manage_pool}, true})
    assert {:error, %{status: 403}} = Pools.configure(c.client, paused)
  end

  test "rate limit survives completed attempts", c do
    assert {:ok, _} =
             Pools.configure(c.client, %{
               c.config
               | "command_id" => "rate",
                 "expected_revision" => 1,
                 "rate_limit" => 1,
                 "window_ms" => 86_400_000
             })

    {_, cmd} = submit(c, "a", 1)
    assert {:ok, _} = Worker.claim(worker(c, "a"), cmd)
    assert {:ok, _} = Worker.start(worker(c, "a"), cmd)
    finish(c, "a", cmd)
    {_, next} = submit(c, "a", 2)
    assert {:error, %{status: 429}} = Worker.claim(worker(c, "a"), next)
    {_, other} = submit(c, "b", 1)
    assert {:ok, _} = Worker.claim(worker(c, "b"), other)
  end

  @tag :postgres
  test "restart preserves fairness credits, the claim and retained session", c do
    {_, a} = submit(c, "a", 1)
    {_, b} = submit(c, "b", 1)

    assert {:ok, _} =
             Pools.configure(c.client, %{
               c.config
               | "command_id" => "warmup",
                 "expected_revision" => 1,
                 "limit" => 0
             })

    assert {:error, %{status: 429}} = Worker.claim(worker(c, "a"), a)
    assert {:error, %{status: 429}} = Worker.claim(worker(c, "b"), b)

    assert {:ok, _} =
             Pools.configure(c.client, %{
               c.config
               | "command_id" => "serve",
                 "expected_revision" => 2
             })

    assert {:ok, receipt} = Worker.claim(worker(c, "b"), b)
    assert {:ok, _} = Worker.start(worker(c, "b"), b)
    binding = Map.put(b, "session_id", "persistent-session")
    assert {:ok, _} = Worker.runtime_prepare(worker(c, "b"), binding)
    assert {:ok, _} = Worker.runtime_bound(worker(c, "b"), binding)
    stop_supervised!({Loom.Instance, c.options[:id]})
    start_supervised!({Loom, c.options})
    assert {:ok, ^receipt} = Worker.claim(worker(c, "b"), b)

    assert {:ok,
            %{"runtime_session" => %{"session_id" => "persistent-session", "state" => "running"}}} =
             Worker.runtime_status(worker(c, "b"), b)

    assert {:error, %{status: 429}} = Worker.claim(worker(c, "a"), a)
    finish(c, "b", b)

    assert {:ok, %{"usage" => %{"held" => 1, "retained_sessions" => 1}}} =
             Pools.get(c.client, %{"pool" => "generation"})

    assert {:ok, _} =
             Worker.runtime_stopped(worker(c, "b"), Map.put(binding, "receipt_ref", "stop"))

    {_, next_b} = submit(c, "b", 2)
    assert {:error, %{status: 429}} = Worker.claim(worker(c, "b"), next_b)
    assert {:ok, _} = Worker.claim(worker(c, "a"), a)
  end

  test "per-account and application ceilings constrain a larger global pool", c do
    config = %{
      c.config
      | "command_id" => "limits",
        "expected_revision" => 1,
        "limit" => 4,
        "application_limit" => 2,
        "account_limit" => 1
    }

    assert {:ok, _} = Pools.configure(c.client, config)
    {_, a} = submit(c, "a", 1)
    {_, b} = submit(c, "b", 1)
    {_, a2} = submit(c, "a", 2)
    {_, b2} = submit(c, "b", 2)
    [a, a2] = Enum.sort_by([a, a2], & &1["attempt_id"])
    [b, b2] = Enum.sort_by([b, b2], & &1["attempt_id"])
    assert {:ok, _} = Worker.claim(worker(c, "b"), b)
    assert {:ok, _} = Worker.claim(worker(c, "a"), a)
    assert {:error, %{status: 429}} = Worker.claim(worker(c, "a"), a2)
    assert {:error, %{status: 429}} = Worker.claim(worker(c, "b"), b2)

    assert {:ok, %{"usage" => %{"held" => 2, "queued" => 2}}} =
             Pools.get(c.client, %{"pool" => "generation"})

    assert {:ok, _} =
             Pools.configure(c.client, %{
               config
               | "command_id" => "drain",
                 "expected_revision" => 2,
                 "limit" => 1
             })

    assert {:ok, _} = Worker.start(worker(c, "a"), a)
    finish(c, "a", a)
    assert {:error, %{status: 429}} = Worker.claim(worker(c, "a"), a2)
  end

  test "unclaimed work from an offline account cannot block an active worker", c do
    {_, _offline} = submit(c, "b", 1)
    {_, online} = submit(c, "a", 1)
    assert {:ok, _} = Worker.claim(worker(c, "a"), online)
  end

  defp submit(c, tenant, n) do
    assert {:ok, %{"workflow_id" => id}} =
             Loom.Client.submit(%{c.client | token: "app:#{tenant}"}, %{
               "command_id" => "submit-#{n}",
               "workflow" => "pool",
               "version" => "1",
               "host_run_id" => "run-#{n}",
               "input" => %{}
             })

    attempt =
      eventually(fn ->
        case Worker.pending(worker(c, tenant), %{"workflow_id" => id}) do
          {:ok, %{"attempts" => [a]}} -> a
          _ -> false
        end
      end)

    {tenant,
     %{"workflow_id" => id, "attempt_id" => attempt["attempt_id"], "claim_id" => "claim-#{id}"}}
  end

  defp finish(c, tenant, cmd) do
    assert {:ok, _} =
             Worker.complete(
               worker(c, tenant),
               Map.merge(cmd, %{
                 "outcome" => "completed",
                 "output" => %{},
                 "receipt_ref" => "done-#{cmd["attempt_id"]}"
               })
             )

    assert {:ok, _} =
             Loom.Testing.await_status(
               __MODULE__.Instance,
               context("app", tenant),
               cmd["workflow_id"],
               :completed
             )
  end

  defp worker(c, t), do: %{c.client | token: "worker:#{t}"}

  defp context(role, t),
    do: %{
      schema_version: 1,
      scope: %{application: "test", tenant: t, resource: "runs"},
      actor: %{id: "#{role}:#{t}", authority_ref: role}
    }

  defp eventually(f, n \\ 500)
  defp eventually(_, 0), do: flunk("pool timeout")

  defp eventually(f, n) do
    case f.() do
      false ->
        Process.sleep(10)
        eventually(f, n - 1)

      v ->
        v
    end
  end
end
