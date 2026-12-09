# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.ReadTokenTest do
  # Run read tokens let a browser read one run and its stream, nothing else;
  # CORS admits only configured origins.
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Finish do
    def execute(envelope, _), do: Loom.Operation.result(envelope, :completed, %{"done" => true})
  end

  @secret String.duplicate("s", 32)

  setup do
    start_supervised!(
      {Loom,
       id: "read-token-#{System.unique_integer([:positive])}",
       name: __MODULE__.Instance,
       storage: :ets,
       authorization: %{module: Policy, options: %{}},
       operations: %{
         {"fixture.finish", "1"} => %{module: Finish, options: %{}, effect: :read_only}
       }}
    )

    definition =
      Loom.Workflow.new("finish",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 1,
          max_attempts: 1,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("finish", "fixture.finish", "1")

    server =
      start_supervised!(
        {Loom.Server,
         [
           instance: __MODULE__.Instance,
           workflows: %{{"finish", "1"} => definition},
           http: [port: 0],
           read_tokens: [secret: @secret],
           cors: [origins: ["https://app.example.com"]],
           authenticate: fn token ->
             {:ok,
              %{
                context: %{
                  schema_version: 1,
                  scope: %{tenant: "t", application: "app", resource: "runs"},
                  actor: %{id: token, authority_ref: token}
                },
                workflows: [{"finish", "1"}],
                roles: [:application]
              }}
           end
         ]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    app = %{url: "http://127.0.0.1:#{port}", token: "app"}

    runs =
      for id <- ["one", "two"] do
        {:ok, %{"workflow_id" => run}} =
          Loom.Client.submit(app, %{
            "command_id" => id,
            "workflow" => "finish",
            "version" => "1",
            "host_run_id" => id,
            "input" => %{}
          })

        run
      end

    %{app: app, runs: runs, port: port}
  end

  defp request(c, method, path, headers) do
    {:ok, {{_, status, _}, response, _}} =
      :httpc.request(method, {~c"http://127.0.0.1:#{c.port}#{path}", headers}, [],
        body_format: :binary
      )

    {status, Map.new(response, fn {k, v} -> {List.to_string(k), List.to_string(v)} end)}
  end

  test "a read token reads its run and stream only", c do
    [one, two] = c.runs

    assert {:ok, %{"token" => token, "workflow_id" => ^one, "expires_at_unix_ms" => _}} =
             Loom.Client.create_read_token(c.app, one, %{"ttl_seconds" => 600})

    reader = %{c.app | token: token}
    assert {:ok, %{"workflow_id" => ^one}} = Loom.Client.get(reader, one)
    assert {:ok, %{"entries" => _}} = Loom.Client.stream(reader, one)
    assert {:error, %{status: 403}} = Loom.Client.get(reader, two)
    assert {:error, %{status: 403}} = Loom.Client.list(reader)
    assert {:error, %{status: 403}} = Loom.Client.create_read_token(reader, one, %{})

    # A changed signature, or another server's secret, is not a credential.
    assert {:error, %{status: 401}} = Loom.Client.get(%{reader | token: token <> "x"}, one)

    {:ok, foreign, _} =
      Loom.Server.ReadToken.mint(
        String.duplicate("o", 32),
        %{
          scope: %{application: "app", tenant: "t", resource: "runs"},
          actor: %{id: "x", authority_ref: "x"}
        },
        [one]
      )

    assert {:error, %{status: 401}} = Loom.Client.get(%{reader | token: foreign}, one)

    assert {:error, %{status: 422}} =
             Loom.Client.create_read_token(c.app, one, %{"ttl_seconds" => 5})
  end

  test "CORS answers allowed origins only", c do
    allowed = [
      {~c"origin", ~c"https://app.example.com"},
      {~c"access-control-request-method", ~c"GET"}
    ]

    assert {204, headers} = request(c, :options, "/v1/runs", allowed)
    assert headers["access-control-allow-origin"] == "https://app.example.com"
    assert headers["access-control-allow-headers"] =~ "authorization"

    assert {403, _} = request(c, :options, "/v1/runs", [{~c"origin", ~c"https://evil.example"}])

    {200, get} =
      request(c, :get, "/v1/runs/#{hd(c.runs)}", [{~c"authorization", ~c"Bearer app"} | allowed])

    assert get["access-control-allow-origin"] == "https://app.example.com"

    {200, other} =
      request(c, :get, "/v1/runs/#{hd(c.runs)}", [
        {~c"authorization", ~c"Bearer app"},
        {~c"origin", ~c"https://evil.example"}
      ])

    refute Map.has_key?(other, "access-control-allow-origin")
  end
end
