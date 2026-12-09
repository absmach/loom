# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.WaitpointHttpTest do
  # POST /v1/waitpoints/:token completes a waitpoint without a credential.
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Approval do
    def execute(envelope, %{owner: owner} = options) do
      {:ok, token} = Loom.Journal.create_waitpoint(options, "link", "approved")
      send(owner, {:token, token})

      case Loom.Journal.wait(options, "approval", "approved", 60_000) do
        {:ok, value} -> Loom.Operation.result(envelope, :completed, %{"decision" => value})
        :timeout -> Loom.Operation.result(envelope, :completed, %{})
      end
    end
  end

  test "an external caller completes a waitpoint over HTTP with no credential" do
    scope = %{application: "app", tenant: "t", resource: "runs"}
    context = %{schema_version: 1, scope: scope, actor: %{id: "app", authority_ref: "grant"}}

    start_supervised!(
      {Loom,
       id: "waitpoint-http-#{System.unique_integer([:positive])}",
       name: __MODULE__.Instance,
       storage: Loom.ServerTestStorage.storage(),
       authorization: %{module: Policy, options: %{}},
       operations: %{
         {"approval", "1"} => %{
           module: Approval,
           options: %{owner: self()},
           effect: :read_only,
           journaled: true
         }
       }}
    )

    definition =
      Loom.Workflow.new("approval",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 2,
          max_attempts: 2,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("approve", "approval", "1")

    server =
      start_supervised!(
        {Loom.Server,
         instance: __MODULE__.Instance,
         workflows: %{{"approval", "1"} => definition},
         http: [port: 0],
         authenticate: fn
           "app" ->
             {:ok, %{context: context, workflows: [{"approval", "1"}], roles: [:application]}}

           _ ->
             :error
         end}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    app = %{url: "http://127.0.0.1:#{port}", token: "app"}

    {:ok, %{"workflow_id" => run}} =
      Loom.Client.submit(app, %{
        "command_id" => "a",
        "host_run_id" => "a",
        "workflow" => "approval",
        "version" => "1",
        "input" => %{}
      })

    assert_receive {:token, token}, 5_000

    Enum.find_value(1..200, fn _ ->
      {:ok, r} = Loom.Client.get(app, run)
      hd(r["steps"])["status"] == "waiting_signal" or (Process.sleep(20) && nil)
    end)

    post = fn path, body ->
      {:ok, {{_, status, _}, _, _}} =
        :httpc.request(
          :post,
          {~c"http://127.0.0.1:#{port}#{path}", [], ~c"application/json", Jason.encode!(body)},
          [],
          []
        )

      status
    end

    assert post.("/v1/waitpoints/#{token}", %{"approved" => true}) == 422
    assert post.("/v1/waitpoints/#{token}", %{"value" => %{"approved" => true}}) == 200
    assert post.("/v1/waitpoints/wp_unknown", %{"value" => 1}) == 404

    Enum.find_value(1..200, fn _ ->
      {:ok, r} = Loom.Client.get(app, run)
      (r["status"] == "completed" and r) || (Process.sleep(20) && nil)
    end)
    |> then(&assert(hd(&1["steps"])["output"] == %{"decision" => %{"approved" => true}}))
  end
end
