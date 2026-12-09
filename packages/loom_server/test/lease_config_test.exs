# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.LeaseConfigTest do
  # Remote leases are configurable per instance and per operation; claims and
  # heartbeats report the granted lease so workers renew in time.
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
    max_steps: 1,
    max_attempts: 1,
    max_duration_ms: 60_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    entry = %{module: Local, options: %{}, effect: :idempotent_mutation, dispatch: :remote}

    start_supervised!(
      {Loom,
       id: "lease-config-#{System.unique_integer([:positive])}",
       name: __MODULE__.Instance,
       storage: Loom.ServerTestStorage.storage(),
       remote: %{max_outstanding: 16, recovery: :explicit, lease_ms: 20_000},
       authorization: %{module: Policy, options: %{}},
       operations: %{
         {"fixture.slow", "1"} => entry,
         {"fixture.fast", "1"} => Map.put(entry, :lease_ms, 3_000)
       }}
    )

    one = fn name, op ->
      Loom.Workflow.new(name, definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("a", op, "1")
    end

    definitions = %{
      {"slow", "1"} => one.("slow", "fixture.slow"),
      {"fast", "1"} => one.("fast", "fixture.fast")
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

  test "the instance lease applies unless the operation sets its own", c do
    for {workflow, lease} <- [{"slow", 20_000}, {"fast", 3_000}] do
      identity = claimable(c, workflow)
      before = System.system_time(:millisecond)

      assert {:ok, %{"lease_ms" => ^lease, "lease_until_unix_ms" => until}} =
               W.claim(c.worker, identity)

      assert_in_delta until - before, lease, 1_000
      assert {:ok, _} = W.start(c.worker, identity)

      assert {:ok, %{"lease_ms" => ^lease}} =
               W.heartbeat(c.worker, Map.put(identity, "sequence", 1))
    end
  end

  test "a worker that stops renewing a short lease loses it in seconds", c do
    identity = claimable(c, "fast")
    {:ok, _} = W.claim(c.worker, identity)
    {:ok, _} = W.start(c.worker, identity)
    Process.sleep(3_300)

    assert {:error, %{status: 409, response: %{"error" => %{"code" => "lease_expired"}}}} =
             W.heartbeat(c.worker, Map.put(identity, "sequence", 1))
  end

  test "leases outside 3 s to 10 min are rejected at startup" do
    for options <- [
          [remote: %{lease_ms: 1_000}],
          [
            operations: %{
              {"x", "1"} => %{module: Local, options: %{}, effect: :read_only, lease_ms: 5_000}
            }
          ],
          [
            operations: %{
              {"x", "1"} => %{
                module: Local,
                options: %{},
                effect: :read_only,
                dispatch: :remote,
                lease_ms: 700_000
              }
            }
          ]
        ] do
      base = [
        id: "bad-lease-#{System.unique_integer([:positive])}",
        storage: :ets,
        operations: %{}
      ]

      assert {:error, _} = Loom.start_link(Keyword.merge(base, options))
    end
  end

  defp claimable(c, workflow) do
    {:ok, %{"workflow_id" => id}} =
      Loom.Client.submit(c.app, %{
        "command_id" => workflow <> "-#{System.unique_integer([:positive])}",
        "host_run_id" => workflow,
        "workflow" => workflow,
        "version" => "1",
        "input" => %{}
      })

    attempt =
      eventually(fn ->
        case W.pending(c.worker, %{"workflow_id" => id}) do
          {:ok, %{"attempts" => [a | _]}} -> a
          _ -> false
        end
      end)

    %{
      "workflow_id" => id,
      "attempt_id" => attempt["attempt_id"],
      "claim_id" => "c-" <> attempt["attempt_id"]
    }
  end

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
