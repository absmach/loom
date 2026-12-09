# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.MCPTest do
  # Workflows as MCP tools over Streamable HTTP: listing, typed calls, input
  # validation as tool errors, long runs read later, and retry deduplication.
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Summarize do
    def execute(envelope, _) do
      text = envelope.input["workflow"]["text"]
      Loom.Operation.result(envelope, :completed, %{"summary" => String.slice(text, 0, 5)})
    end
  end

  @limits %{
    max_steps: 2,
    max_attempts: 1,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    start_supervised!(
      {Loom,
       id: "mcp-#{System.unique_integer([:positive])}",
       name: __MODULE__.Instance,
       storage: :ets,
       authorization: %{module: Policy, options: %{}},
       operations: %{
         {"text.summarize", "1"} => %{module: Summarize, options: %{}, effect: :read_only}
       }}
    )

    schema = %{
      "type" => "object",
      "properties" => %{"text" => %{"type" => "string", "minLength" => 1}},
      "required" => ["text"],
      "additionalProperties" => false
    }

    summarize =
      Loom.Workflow.new("summarize",
        definition_version: "1",
        policy_version: "1",
        limits: @limits,
        description: "Summarize a text in five characters.",
        input_schema: schema
      )
      |> Loom.Workflow.operation("short", "text.summarize", "1")

    # Waits for a signal that never comes during the test: always still running.
    hold =
      Loom.Workflow.new("hold", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.wait("hold", "go", 60_000)

    server =
      start_supervised!(
        {Loom.Server,
         [
           instance: __MODULE__.Instance,
           workflows: %{{"summarize", "1"} => summarize, {"hold", "1"} => hold},
           http: [port: 0],
           authenticate: fn token ->
             {:ok,
              %{
                context: %{
                  schema_version: 1,
                  scope: %{tenant: "t", application: "app", resource: "mcp"},
                  actor: %{id: token, authority_ref: token}
                },
                workflows: [{"summarize", "1"}, {"hold", "1"}],
                roles: [:application]
              }}
           end
         ]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{url: ~c"http://127.0.0.1:#{port}/v1/mcp"}
  end

  defp rpc(c, body, session \\ nil) do
    headers =
      [
        {~c"authorization", ~c"Bearer agent"},
        {~c"accept", ~c"application/json, text/event-stream"}
      ] ++
        if(session, do: [{~c"mcp-session-id", String.to_charlist(session)}], else: [])

    {:ok, {{_, status, _}, response_headers, reply}} =
      :httpc.request(:post, {c.url, headers, ~c"application/json", Jason.encode!(body)}, [],
        body_format: :binary
      )

    session = for {~c"mcp-session-id", v} <- response_headers, do: List.to_string(v)
    {status, if(reply == "", do: nil, else: Jason.decode!(reply)), List.first(session)}
  end

  defp call(c, session, id, name, arguments) do
    {200, %{"result" => result}, _} =
      rpc(
        c,
        %{
          jsonrpc: "2.0",
          id: id,
          method: "tools/call",
          params: %{name: name, arguments: arguments}
        },
        session
      )

    result
  end

  test "an agent lists the workflows as tools and runs one", c do
    {200, %{"result" => init}, session} =
      rpc(c, %{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{
          protocolVersion: "2025-06-18",
          capabilities: %{},
          clientInfo: %{name: "test", version: "1"}
        }
      })

    assert init["protocolVersion"] == "2025-06-18"
    assert init["capabilities"]["tools"]
    assert is_binary(session)
    assert {202, nil, _} = rpc(c, %{jsonrpc: "2.0", method: "notifications/initialized"}, session)

    {200, %{"result" => %{"tools" => tools}}, _} =
      rpc(c, %{jsonrpc: "2.0", id: 2, method: "tools/list"}, session)

    by_name = Map.new(tools, &{&1["name"], &1})
    assert Map.keys(by_name) |> Enum.sort() == ["hold", "loom_get_run", "summarize"]
    assert by_name["summarize"]["description"] == "Summarize a text in five characters."
    assert by_name["summarize"]["inputSchema"]["required"] == ["text"]

    result = call(c, session, 3, "summarize", %{"text" => "hello world"})
    assert result["isError"] == false

    assert %{
             "status" => "completed",
             "output" => %{"short" => %{"summary" => "hello"}},
             "workflow_id" => run
           } =
             result["structuredContent"]

    # The same request retried in the session reaches the same run.
    assert call(c, session, 3, "summarize", %{"text" => "hello world"})["structuredContent"][
             "workflow_id"
           ] == run

    refute call(c, session, 4, "summarize", %{"text" => "hello world"})["structuredContent"][
             "workflow_id"
           ] == run
  end

  test "invalid input is a tool error and long runs are read later", c do
    {200, _, session} =
      rpc(c, %{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{protocolVersion: "2025-11-25"}
      })

    bad = call(c, session, 2, "summarize", %{"text" => ""})
    assert bad["isError"] == true
    assert hd(bad["content"])["text"] =~ "too_short"
    assert call(c, session, 3, "summarize", %{"other" => 1})["isError"] == true

    {200, %{"error" => %{"code" => -32602}}, _} =
      rpc(
        c,
        %{
          jsonrpc: "2.0",
          id: 4,
          method: "tools/call",
          params: %{name: "missing", arguments: %{}}
        },
        session
      )

    task = Task.async(fn -> call(c, session, 5, "hold", %{}) end)
    held = Task.await(task, 30_000)
    assert %{"status" => "running", "workflow_id" => run} = held["structuredContent"]
    assert hd(held["content"])["text"] =~ "loom_get_run"

    read = call(c, session, 6, "loom_get_run", %{"workflow_id" => run, "wait_seconds" => 0})
    assert read["structuredContent"]["status"] == "running"
  end

  test "submission checks input_schema for every caller, not only MCP", c do
    _ = c

    definition =
      Loom.Workflow.new("typed",
        definition_version: "1",
        policy_version: "1",
        limits: @limits,
        input_schema: %{
          "type" => "object",
          "required" => ["n"],
          "properties" => %{"n" => %{"type" => "integer", "maximum" => 5}}
        }
      )
      |> Loom.Workflow.operation("short", "text.summarize", "1")

    context = %{
      schema_version: 1,
      scope: %{tenant: "t", application: "app", resource: "mcp"},
      actor: %{id: "u", authority_ref: "u"}
    }

    assert {:error, %{code: :invalid_input, path: [:input, "n"], reason: :above_maximum}} =
             Loom.submit(
               __MODULE__.Instance,
               context,
               Loom.Workflow.submission(definition, "a", "a", %{"n" => 9})
             )

    bad = %{definition | input_schema: %{"type" => "object", "pattern" => "x"}}
    assert {:error, %{reason: :unsupported_keyword}} = Loom.Workflow.validate(bad)
  end
end
