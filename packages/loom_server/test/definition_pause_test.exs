# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.DefinitionPauseTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Operation do
    def execute(envelope, _), do: Loom.Operation.result(envelope, :completed, %{})
  end

  setup do
    entry = %{module: Operation, options: %{}, effect: :read_only}
    definition = Loom.Testing.fixture()

    start_supervised!(
      {Loom,
       id: "http-pause-#{System.unique_integer([:positive])}",
       name: __MODULE__.Instance,
       storage: Loom.ServerTestStorage.storage(),
       authorization: %{module: Policy, options: %{}},
       operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}}
    )

    server =
      start_supervised!(
        {Loom.Server,
         instance: __MODULE__.Instance,
         workflows: %{{"draft-review", "1"} => definition},
         http: [port: 0],
         authenticate: fn token ->
           {:ok,
            %{
              context: %{
                schema_version: 1,
                scope: %{application: "a", tenant: "t", resource: "r"},
                actor: %{id: token, authority_ref: token}
              },
              workflows: [{"draft-review", "1"}],
              roles: if(token == "op", do: [:application, :operator], else: [:application])
            }}
         end}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"
    %{op: %{url: url, token: "op"}, app: %{url: url, token: "app"}}
  end

  defp submission(id),
    do: %{
      "command_id" => id,
      "workflow" => "draft-review",
      "version" => "1",
      "host_run_id" => id,
      "input" => %{}
    }

  test "operators pause a definition over HTTP in reject and hold modes", c do
    assert {:error, %{status: 403}} = Loom.Client.definition_pause(c.app, "draft-review")

    assert {:ok, %{"paused" => false, "revision" => 0}} =
             Loom.Client.definition_pause(c.op, "draft-review")

    pause = %{
      "command_id" => "p1",
      "expected_revision" => 0,
      "paused" => true,
      "reason" => "deploy",
      "mode" => "reject"
    }

    assert {:error, %{status: 403}} =
             Loom.Client.set_definition_pause(c.app, "draft-review", pause)

    assert {:ok, %{"paused" => true, "revision" => 1}} =
             Loom.Client.set_definition_pause(c.op, "draft-review", pause)

    assert {:error, %{status: 409, response: %{"error" => %{"code" => "definition_paused"}}}} =
             Loom.Client.submit(c.app, submission("blocked"))

    resume = %{
      "command_id" => "p2",
      "expected_revision" => 1,
      "paused" => false,
      "reason" => "done"
    }

    assert {:ok, %{"paused" => false}} =
             Loom.Client.set_definition_pause(c.op, "draft-review", resume)

    assert {:ok, %{"workflow_id" => _}} = Loom.Client.submit(c.app, submission("blocked"))

    hold = %{
      "command_id" => "p3",
      "expected_revision" => 2,
      "paused" => true,
      "reason" => "incident",
      "mode" => "hold",
      "max_held" => 5,
      "release_per_second" => 2
    }

    assert {:ok, %{"mode" => "hold", "max_held" => 5}} =
             Loom.Client.set_definition_pause(c.op, "draft-review", hold)

    assert {:ok, %{"workflow_id" => held}} = Loom.Client.submit(c.app, submission("held"))
    assert {:ok, %{"status" => "held"}} = Loom.Client.get(c.app, held)

    assert {:ok, %{"held_count" => 1, "release_per_second" => 2}} =
             Loom.Client.definition_pause(c.op, "draft-review")

    bad = %{hold | "command_id" => "p4", "expected_revision" => 3, "mode" => "queue"}
    assert {:error, %{status: 422}} = Loom.Client.set_definition_pause(c.op, "draft-review", bad)
  end
end
