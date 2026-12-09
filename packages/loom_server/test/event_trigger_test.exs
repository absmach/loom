# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.EventTriggerTest do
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
       id: "http-triggers-#{System.unique_integer([:positive])}",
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

  test "triggers are created from registered workflows and events start matching runs", c do
    create = %{
      "command_id" => "create-paid",
      "trigger_id" => "paid",
      "event_type" => "order.paid",
      "workflow" => "draft-review",
      "version" => "1",
      "input" => %{"source" => "http"},
      "enabled" => true,
      "reason" => "start review on payment",
      "filter" => [%{"path" => ["tier"], "equals" => "gold"}]
    }

    assert {:ok, %{"trigger_id" => "paid", "revision" => 1, "name" => "draft-review"}} =
             Loom.Client.create_event_trigger(c.app, create)

    assert {:error, %{status: 403}} =
             Loom.Client.create_event_trigger(c.app, %{
               create
               | "workflow" => "unknown",
                 "command_id" => "x"
             })

    event = %{"event_id" => "evt-1", "type" => "order.paid", "payload" => %{"tier" => "gold"}}

    assert {:ok,
            %{"runs" => [%{"trigger_id" => "paid", "status" => "accepted", "workflow_id" => run}]}} =
             Loom.Client.publish_event(c.app, event)

    assert {:ok, %{"runs" => [%{"workflow_id" => ^run}]}} =
             Loom.Client.publish_event(c.app, event)

    assert {:ok, %{"status" => _}} = Loom.Client.get(c.app, run)

    assert {:ok, %{"runs" => []}} =
             Loom.Client.publish_event(c.app, %{
               event
               | "event_id" => "evt-2",
                 "payload" => %{"tier" => "basic"}
             })

    batched = %{
      create
      | "command_id" => "create-digest",
        "trigger_id" => "digest",
        "event_type" => "comment.added",
        "filter" => []
    }

    assert {:ok, %{"batch" => %{"max_size" => 2, "timeout_ms" => 60_000}}} =
             Loom.Client.create_event_trigger(
               c.app,
               Map.put(batched, "batch", %{"max_size" => 2, "timeout_ms" => 60_000})
             )

    # Operators beyond equality arrive over HTTP like any filter.
    large = %{
      batched
      | "command_id" => "create-large",
        "trigger_id" => "large",
        "event_type" => "order.placed",
        "filter" => [
          %{"path" => ["total"], "gte" => 500},
          %{"path" => ["region"], "in" => ["eu", "uk"]},
          %{"path" => ["coupon"], "exists" => false}
        ]
    }

    assert {:ok, _} = Loom.Client.create_event_trigger(c.app, large)

    placed = %{
      "event_id" => "pl-1",
      "type" => "order.placed",
      "payload" => %{"total" => 750, "region" => "uk"}
    }

    assert {:ok, %{"runs" => [%{"trigger_id" => "large"}]}} =
             Loom.Client.publish_event(c.app, placed)

    assert {:ok, %{"runs" => []}} =
             Loom.Client.publish_event(c.app, %{
               placed
               | "event_id" => "pl-2",
                 "payload" => %{"total" => 750, "region" => "us"}
             })

    assert {:error, %{status: 422}} =
             Loom.Client.create_event_trigger(c.app, %{
               large
               | "command_id" => "bad-op",
                 "trigger_id" => "bad-op",
                 "filter" => [%{"path" => ["total"], "gte" => 1, "lt" => 2}]
             })

    # A group: VIP orders, or large orders outside the US.
    vip = %{
      large
      | "command_id" => "create-vip",
        "trigger_id" => "vip",
        "event_type" => "order.flagged",
        "filter" => [
          %{
            "any_of" => [
              %{"path" => ["vip"], "equals" => true},
              %{
                "all_of" => [
                  %{"path" => ["total"], "gte" => 500},
                  %{"path" => ["region"], "not_equals" => "us"}
                ]
              }
            ]
          }
        ]
    }

    assert {:ok, _} = Loom.Client.create_event_trigger(c.app, vip)

    flagged = fn id, payload ->
      {:ok, %{"runs" => runs}} =
        Loom.Client.publish_event(c.app, %{
          "event_id" => id,
          "type" => "order.flagged",
          "payload" => payload
        })

      length(runs)
    end

    assert flagged.("fl-1", %{"vip" => true, "total" => 1, "region" => "us"}) == 1
    assert flagged.("fl-2", %{"total" => 900, "region" => "eu"}) == 1
    assert flagged.("fl-3", %{"total" => 900, "region" => "us"}) == 0

    assert {:error, %{status: 422}} =
             Loom.Client.create_event_trigger(c.app, %{
               vip
               | "command_id" => "bad-group",
                 "trigger_id" => "bad-group",
                 "filter" => [%{"any_of" => [], "path" => ["x"]}]
             })

    comment = %{"event_id" => "cm-1", "type" => "comment.added", "payload" => %{}}

    assert {:ok, %{"runs" => [%{"status" => "batched", "batch_size" => 1}]}} =
             Loom.Client.publish_event(c.app, comment)

    assert {:ok, %{"runs" => [%{"status" => "accepted", "batch_size" => 2}]}} =
             Loom.Client.publish_event(c.app, %{comment | "event_id" => "cm-2"})

    assert {:error, %{status: 422}} =
             Loom.Client.create_event_trigger(
               c.app,
               Map.put(%{batched | "command_id" => "bad", "trigger_id" => "bad"}, "batch", %{
                 "max_size" => 0,
                 "timeout_ms" => 1000
               })
             )

    assert {:ok,
            %{
              "event_triggers" => [
                %{"trigger_id" => "digest"},
                %{"trigger_id" => "large"},
                %{"trigger_id" => "paid", "enabled" => true},
                %{"trigger_id" => "vip"}
              ]
            }} =
             Loom.Client.event_triggers(c.app)

    off = %{
      "command_id" => "off",
      "expected_revision" => 1,
      "enabled" => false,
      "reason" => "pause"
    }

    assert {:ok, %{"enabled" => false, "revision" => 2}} =
             Loom.Client.set_event_trigger(c.app, "paid", off)

    assert {:ok, %{"enabled" => false}} = Loom.Client.event_trigger(c.app, "paid")
  end
end
