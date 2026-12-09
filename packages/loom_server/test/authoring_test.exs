# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.AuthoringTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(:observe_authoring, %{actor: %{id: "denied"}}, _, _), do: :deny

    def authorize(
          :observe_operation,
          %{actor: %{id: "limited"}},
          %{operation: "fixture.review"},
          _
        ),
        do: :deny

    def authorize(:observe_workflow_definition, %{actor: %{id: "limited"}}, _, _), do: :deny
    def authorize(_, _, _, _), do: :allow
  end

  setup do
    instance =
      start_supervised!(
        {Loom,
         id: "authoring-http-#{System.unique_integer([:positive])}",
         storage: Loom.ServerTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations:
           Map.new(
             ["fixture.draft", "fixture.review"],
             &{{&1, "1"},
              %{module: __MODULE__, options: %{secret: "never-expose"}, effect: :read_only}}
           )}
      )

    authenticate = fn token ->
      context = %{
        schema_version: 1,
        scope: %{application: "authoring", tenant: token, resource: "fixture"},
        actor: %{id: token, authority_ref: token}
      }

      {:ok,
       %{
         context: context,
         workflows: [{"draft-review", "1"}],
         roles: if(token == "worker", do: [:worker], else: [:application])
       }}
    end

    server =
      start_supervised!(
        {Loom.Server,
         instance: instance,
         http: [port: 0],
         authenticate: authenticate,
         workflows: %{{"draft-review", "1"} => Loom.Testing.fixture()},
         operation_contracts: %{
           {"fixture.draft", "1"} => %{
             "description" => "Draft",
             "input_schema" => %{"type" => "object"},
             "output_schema" => %{"type" => "object"}
           }
         }}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    {:ok, client: %{url: "http://127.0.0.1:#{port}", token: "full"}}
  end

  test "scoped and role-filtered catalogue, private data exclusion and cursor binding", %{
    client: client
  } do
    assert {:ok, page} = Loom.Client.authoring_catalogue(client, limit: 1)
    assert page["has_more"]
    refute Jason.encode!(page) =~ "never-expose"
    refute Jason.encode!(page) =~ "module"

    assert {:ok, next} =
             Loom.Client.authoring_catalogue(client, limit: 1, cursor: page["next_cursor"])

    assert hd(next["entries"])["operation"] == "fixture.review"
    limited = %{client | token: "limited"}
    assert {:ok, visible} = Loom.Client.authoring_catalogue(limited)
    assert length(visible["entries"]) == 1

    assert {:error, %{status: 409}} =
             Loom.Client.authoring_catalogue(limited, cursor: page["next_cursor"])

    assert {:error, %{status: 403}} = Loom.Client.authoring_catalogue(%{client | token: "denied"})
    assert {:error, %{status: 403}} = Loom.Client.authoring_schema(%{client | token: "worker"})
    assert {:error, %{status: 422}} = Loom.Client.authoring_catalogue(client, limit: 21)
    assert {:error, %{status: 422}} = Loom.Client.authoring_catalogue(client, private: "anything")
  end

  test "schema and validation have no execution side effect and preserve diagnostics", %{
    client: client
  } do
    {:ok, bytes} = Loom.Authoring.encode(Loom.Testing.fixture())
    definition = Jason.decode!(bytes)
    assert {:ok, schema} = Loom.Client.authoring_schema(client)
    assert schema["capabilities"]["profile"] == "workflow-v1"
    assert {:ok, %{"valid" => true}} = Loom.Client.validate_definition(client, definition)
    bad = put_in(definition, ["steps", Access.at(1), "dependencies"], ["missing"])

    assert {:ok, %{"valid" => false, "diagnostics" => [%{"path" => "/steps/1/dependencies/0"}]}} =
             Loom.Client.validate_definition(client, bad)

    assert {:ok, %{"valid" => false, "diagnostics" => [%{"code" => "operation_unavailable"}]}} =
             Loom.Client.validate_definition(%{client | token: "limited"}, definition)

    assert {:error, %{status: 403}} =
             Loom.Client.validate_definition(%{client | token: "denied"}, definition)

    assert {:ok, %{"workflows" => []}} = Loom.Client.list(client)
  end

  test "definition validation rejects a JSON string wrapping source", %{client: client} do
    {:ok, bytes} = Loom.Authoring.encode(Loom.Testing.fixture())
    assert {:error, %{status: 422}} = Loom.Client.validate_definition(client, bytes)
  end

  test "expected definition digest binds submission to the reviewed registered source", %{
    client: client
  } do
    body = %{
      "command_id" => "binding",
      "host_run_id" => "binding",
      "workflow" => "draft-review",
      "version" => "1",
      "input" => %{},
      "expected_definition_digest" => String.duplicate("0", 64)
    }

    assert {:error,
            %{status: 409, response: %{"error" => %{"code" => "definition_version_conflict"}}}} =
             Loom.Client.submit(client, body)

    assert {:error, %{status: 422}} =
             Loom.Client.submit(client, Map.put(body, "expected_definition_digest", 42))

    assert {:ok, %{"workflows" => []}} = Loom.Client.list(client)
  end
end
