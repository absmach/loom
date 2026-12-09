# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomOverloadTest do
  # A store that sheds work (pool exhausted) must slow an instance down, never
  # stop it: clients see `unavailable` and retry; the engine's own work waits
  # for its next turn instead of crashing services and restarting the instance.
  use ExUnit.Case, async: false
  @moduletag :postgres
  @moduletag timeout: 180_000

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Echo do
    @behaviour Loom.Operation
    def execute(envelope, _), do: Loom.Operation.result(envelope, :completed, envelope.input)
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "overload"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 4,
    max_attempts: 1,
    max_duration_ms: 120_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  # Two connections, a queue of four and a short wait: every burst is shed.
  setup do
    config = %{
      host: "127.0.0.1",
      port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
      database: "loom_pg3",
      username: "loom_runtime",
      password: System.fetch_env!("LOOM_PG_TEST_RUNTIME_PASSWORD"),
      tls: :local,
      pool_size: 2,
      queue_max: 4,
      checkout_timeout_ms: 200
    }

    {:ok, pool} = Loom.Postgres.start_pool(:loom_sdk_pg_overload_pool, config)
    on_exit(fn -> Loom.Postgres.stop_pool(pool) end)

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: {:postgres, pool},
         authorization: %{module: Policy, options: %{}},
         operations: %{{"fixture.echo", "1"} => %{module: Echo, options: %{}, effect: :read_only}}},
        restart: :temporary
      )

    %{i: i}
  end

  # A well-behaved client: retry `unavailable` with capped, jittered backoff.
  defp retrying(fun, deadline, backoff \\ 20) do
    case fun.() do
      {:error, %{code: :unavailable}} = shed ->
        if System.monotonic_time(:millisecond) > deadline do
          shed
        else
          Process.sleep(backoff + :rand.uniform(backoff))
          retrying(fun, deadline, min(backoff * 2, 500))
        end

      other ->
        other
    end
  end

  defp services(i),
    do: Enum.map(Supervisor.which_children(i), fn {id, pid, _, _} -> {id, pid} end)

  test "an instance whose store sheds work keeps running and finishes every run", %{i: i} do
    before = services(i)

    d =
      Loom.Workflow.new("shed",
        definition_version: "1",
        policy_version: "1",
        limits: @limits,
        flow: Loom.Workflow.flow(["k"], max_running: 4)
      )
      |> Loom.Workflow.operation("first", "fixture.echo", "1")
      |> Loom.Workflow.wait("hold", "go", 120_000)
      |> Loom.Workflow.operation("last", "fixture.echo", "1")

    deadline = System.monotonic_time(:millisecond) + 90_000

    results =
      1..40
      |> Task.async_stream(
        fn n ->
          id = "shed-#{n}"
          submission = Loom.Workflow.submission(d, id, id, %{"k" => rem(n, 3)})

          {:ok, %{workflow_id: run}} =
            retrying(fn -> Loom.submit(i, @context, submission) end, deadline)

          signal(i, run, deadline)
          {run, finished(i, run, deadline)}
        end,
        max_concurrency: 40,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, r} -> r end)

    assert Enum.reject(results, &match?({_, :completed}, &1)) == []
    assert services(i) == before
  end

  defp signal(i, run, deadline) do
    {:ok, s} = retrying(fn -> Loom.get(i, @context, run) end, deadline)

    cond do
      Enum.find(s.steps, &(&1.id == "hold")).status == :waiting_signal ->
        signalled =
          retrying(
            fn ->
              Loom.signal(i, @context, %{
                schema_version: 1,
                command_id: "go-#{run}",
                workflow_id: run,
                expected_revision: s.revision,
                step_id: "hold",
                signal_name: "go",
                value: %{}
              })
            end,
            deadline
          )

        case signalled do
          {:ok, _} -> :ok
          {:error, %{code: :stale_revision}} -> signal(i, run, deadline)
          other -> flunk("#{run}: signal #{inspect(other)}")
        end

      s.status in [:completed, :failed, :cancelled] ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk(
          "#{run} never waited: #{s.status} #{inspect(Enum.map(s.steps, &{&1.id, &1.status}))}"
        )

      true ->
        Process.sleep(50)
        signal(i, run, deadline)
    end
  end

  defp finished(i, run, deadline) do
    {:ok, s} = retrying(fn -> Loom.get(i, @context, run) end, deadline)

    cond do
      s.status in [:completed, :failed, :cancelled] ->
        s.status

      System.monotonic_time(:millisecond) > deadline ->
        {s.status, Enum.map(s.steps, &{&1.id, &1.status})}

      true ->
        Process.sleep(50)
        finished(i, run, deadline)
    end
  end
end
