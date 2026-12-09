# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.RemoteRetryTest do
  use ExUnit.Case, async: false
  alias Loom.Client.Worker, as: W

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule NeverExecute do
    def execute(_, _), do: raise("remote dispatch invoked local executor")
  end

  setup do
    entry = %{module: NeverExecute, options: %{}, effect: :idempotent_mutation, dispatch: :remote}

    start_supervised!(
      {Loom,
       id: "remote-retry-#{System.unique_integer([:positive])}",
       name: __MODULE__.Instance,
       storage: Loom.ServerTestStorage.storage(),
       authorization: %{module: Policy, options: %{}},
       operations: %{{"fixture.draft", "1"} => entry}}
    )

    definition =
      Loom.Workflow.new("retrying",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 8,
          max_attempts: 3,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("draft", "fixture.draft", "1",
        retry: %{max_attempts: 3, initial_delay_ms: 0}
      )

    server =
      start_supervised!(
        {Loom.Server,
         [
           instance: __MODULE__.Instance,
           workflows: %{{"retrying", "1"} => definition},
           http: [port: 0],
           authenticate: fn token ->
             {:ok,
              %{
                context: %{
                  schema_version: 1,
                  scope: %{tenant: "test", application: "app", resource: "runs"},
                  actor: %{id: token, authority_ref: token}
                },
                workflows: [{"retrying", "1"}],
                roles: if(token == "app", do: [:application], else: [:worker])
              }}
           end
         ]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    app = %{url: "http://127.0.0.1:#{port}", token: "app"}

    {:ok, %{"workflow_id" => id}} =
      Loom.Client.submit(app, %{
        "command_id" => "submit",
        "workflow" => "retrying",
        "version" => "1",
        "host_run_id" => "host",
        "input" => %{}
      })

    %{app: app, worker: %{app | token: "worker"}, id: id}
  end

  test "a remote failure is retried as a new attempt; retryable false makes it final", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)
    assert {:ok, _} = W.complete(c.worker, Map.put(failure(first), "retry_after_ms", 50))

    second = claim(c, 2)
    refute second["attempt_id"] == first["attempt_id"]
    assert {:ok, _} = W.start(c.worker, second)
    assert {:ok, _} = W.complete(c.worker, Map.put(failure(second), "retryable", false))

    assert {:ok, %{"status" => "failed", "steps" => [%{"attempts" => attempts}]}} =
             eventually(fn ->
               case Loom.Client.get(c.app, c.id) do
                 {:ok, %{"status" => "failed"}} = done -> done
                 _ -> false
               end
             end)

    assert attempts |> Enum.map(& &1["retry"]["status"]) |> Enum.sort() ==
             ["automatic_retry", "original"]

    assert Enum.find(attempts, &(&1["number"] == 1))["retry"]["delay_ms"] == 50

    assert {:ok, %{"attempts" => []}} = W.pending(c.worker, %{"workflow_id" => c.id})
  end

  test "invalid retryable and retry_after_ms values are rejected", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)

    for {field, value} <- [{"retryable", "no"}, {"retry_after_ms", -1}, {"retry_after_ms", "5"}] do
      assert {:error, %{status: status}} =
               W.complete(c.worker, Map.put(failure(first), field, value))

      assert status in [400, 422]
    end
  end

  defp claim(c, generation) do
    attempt =
      eventually(fn ->
        case W.pending(c.worker, %{"workflow_id" => c.id}) do
          {:ok, %{"attempts" => [a | _]}} -> a
          _ -> false
        end
      end)

    command = %{
      "workflow_id" => c.id,
      "attempt_id" => attempt["attempt_id"],
      "claim_id" => "claim-" <> attempt["attempt_id"]
    }

    assert {:ok, %{"envelope" => %{"generation" => ^generation}}} = W.claim(c.worker, command)
    command
  end

  defp failure(command),
    do:
      Map.merge(command, %{
        "outcome" => "failed",
        "output" => %{"reason" => "transient"},
        "receipt_ref" => "failure-receipt"
      })

  defp eventually(fun, tries \\ 300)
  defp eventually(_, 0), do: flunk("condition timed out")

  defp eventually(fun, tries) do
    case fun.() do
      false ->
        Process.sleep(10)
        eventually(fun, tries - 1)

      value ->
        value
    end
  end
end
