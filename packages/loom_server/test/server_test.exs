defmodule Loom.ServerTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, context, _, %{grants: grants}) do
      if :ets.lookup(grants, context.actor.authority_ref) == [{context.actor.authority_ref, true}],
         do: :allow,
         else: :deny
    end
  end

  defmodule Operation do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:executed, envelope.scope.application, envelope.operation})
      send(owner, {:input_seen, envelope.input["workflow"]})
      Loom.Operation.result(envelope, :completed, %{"value" => "deterministic"})
    end
  end

  setup tags do
    grants = :ets.new(:grants, [:public])
    :ets.insert(grants, [{"a", true}, {"b", true}])
    contexts = Map.new(["a", "b"], &{&1, context(&1)})
    entry = %{module: Operation, options: %{owner: self()}, effect: :read_only}

    instance =
      start_supervised!(
        {Loom,
         id: "server-#{System.unique_integer([:positive])}",
         storage: :ets,
         event_history_limit: Map.get(tags, :event_history_limit, 10_000),
         authorization: %{module: Policy, options: %{grants: grants}},
         operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}}
      )

    config = [
      instance: instance,
      workflows: %{{"draft-review", "1"} => Loom.Testing.fixture()},
      authenticate: fn token ->
        case Map.fetch(contexts, token) do
          {:ok, c} -> {:ok, %{context: c, workflows: [{"draft-review", "1"}]}}
          :error -> :error
        end
      end
    ]

    server = start_supervised!({Loom.Server, config ++ [http: [port: 0]]})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    client = %{url: "http://127.0.0.1:#{port}", token: "a"}
    %{client: client, instance: instance, grants: grants, config: config}
  end

  test "two HTTP clients isolate submissions and replay without repeating operations", c do
    command = submission()
    assert {:ok, %{"workflow_id" => id}} = Loom.Client.submit(c.client, command)

    assert {:ok, _} =
             Loom.Testing.await_status(c.instance, context("a"), id, :waiting_for_approval)

    assert_receive {:executed, "a", "fixture.draft"}
    assert_receive {:executed, "a", "fixture.review"}
    assert {:ok, %{"workflow_id" => ^id}} = Loom.Client.submit(c.client, command)
    refute_received {:executed, "a", _}

    assert {:error, %{status: 409, response: %{"error" => %{"code" => "idempotency_conflict"}}}} =
             Loom.Client.submit(c.client, %{command | "input" => %{"changed" => true}})

    other = %{c.client | token: "b"}
    assert {:error, %{status: 404}} = Loom.Client.get(other, id)
    assert {:error, %{status: 404}} = Loom.Client.events(other, id)
    assert {:ok, %{"workflow_id" => other_id}} = Loom.Client.submit(other, command)
    assert other_id != id

    assert {:ok, _} =
             Loom.Testing.await_status(c.instance, context("b"), other_id, :waiting_for_approval)

    assert {:error, %{status: 422}} =
             Loom.Client.submit(c.client, Map.put(command, "scope", %{"application" => "b"}))

    assert {:error, %{status: 403}} =
             Loom.Client.submit(c.client, %{command | "workflow" => "unregistered"})

    assert {:error, %{status: 401}} = Loom.Client.get(%{c.client | token: "invalid"}, id)

    :ets.insert(c.grants, {"a", false})
    assert {:error, %{status: 403}} = Loom.Client.submit(c.client, command)
    assert {:error, %{status: 403}} = Loom.Client.get(c.client, id)
    assert {:error, %{status: 403}} = Loom.Client.events(c.client, id)
  end

  test "approval and cancellation retain reviewed revision and replay receipts", c do
    {:ok, %{"workflow_id" => id}} = Loom.Client.submit(c.client, submission())

    {:ok, snapshot} =
      Loom.Testing.await_status(c.instance, context("a"), id, :waiting_for_approval)

    {:ok, native} = Loom.Workflow.decision(snapshot, "accept", "approve", :approve, "receipt")
    command = native |> Map.drop([:schema_version, :workflow_id]) |> wire()

    assert {:error, %{status: 404}} =
             Loom.Client.decide_gate(%{c.client | token: "b"}, id, command)

    assert {:error, %{status: 409}} =
             Loom.Client.decide_gate(c.client, id, %{command | "expected_revision" => 0})

    assert {:ok, receipt} = Loom.Client.decide_gate(c.client, id, command)
    assert {:ok, ^receipt} = Loom.Client.decide_gate(c.client, id, command)
    assert {:ok, _} = Loom.Testing.await_status(c.instance, context("a"), id, :completed)

    {:ok, %{"workflow_id" => cancel_id}} =
      Loom.Client.submit(c.client, %{submission() | "command_id" => "cancel-run"})

    {:ok, snapshot} =
      Loom.Testing.await_status(c.instance, context("a"), cancel_id, :waiting_for_approval)

    command = %{
      "command_id" => "cancel",
      "expected_revision" => snapshot.revision,
      "reason" => "test"
    }

    assert {:error, %{status: 404}} =
             Loom.Client.cancel(%{c.client | token: "b"}, cancel_id, command)

    assert {:ok, receipt} = Loom.Client.cancel(c.client, cancel_id, command)
    assert {:ok, ^receipt} = Loom.Client.cancel(c.client, cancel_id, command)
    assert {:ok, _} = Loom.Testing.await_status(c.instance, context("a"), cancel_id, :cancelled)
  end

  test "JSON and SSE replay use durable event sequences and reject invalid cursors", c do
    {:ok, %{"workflow_id" => id}} = Loom.Client.submit(c.client, submission())
    {:ok, _} = Loom.Testing.await_status(c.instance, context("a"), id, :waiting_for_approval)
    assert {:ok, page} = Loom.Client.events(c.client, id, limit: 2)
    assert length(page["events"]) == 2
    assert page["has_more"]
    assert page["event_history"]["limit"] == 10_000
    cursor = page["next_cursor"]
    assert {:ok, next} = Loom.Client.events(c.client, id, after_sequence: cursor)
    assert Enum.all?(next["events"], &(&1["sequence"] > cursor))

    url = String.to_charlist(c.client.url <> "/v1/runs/#{id}/events?after_sequence=0")

    headers = [
      {~c"authorization", ~c"Bearer a"},
      {~c"accept", ~c"text/event-stream"},
      {~c"last-event-id", String.to_charlist(to_string(cursor))}
    ]

    assert {:ok, {{_, 200, _}, _, stream}} =
             :httpc.request(:get, {url, headers}, [timeout: 5_000], body_format: :binary)

    assert stream =~ "id: #{cursor + 1}\n"
    refute stream =~ "id: #{cursor}\n"
    assert {:error, %{status: 409}} = Loom.Client.events(c.client, id, after_sequence: 99_999)
    assert {:error, %{status: 422}} = Loom.Client.events(c.client, id, limit: "bad")
    assert {:error, %{status: 422}} = Loom.Client.events(c.client, id, after_sequence: -1)
  end

  test "HTTP boundary rejects malformed and oversized bodies before submission", c do
    for {body, expected} <- [{"{", 422}, {"[]", 422}, {String.duplicate("x", 131_073), 413}] do
      conn =
        Plug.Test.conn(:post, "/v1/runs", body)
        |> Plug.Conn.put_req_header("authorization", "Bearer a")
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Loom.Server.Router.call(Loom.Server.Router.init(c.config))

      assert conn.status == expected
    end

    conn =
      Plug.Test.conn(:post, "/v1/runs", "{}")
      |> Loom.Server.Router.call(Loom.Server.Router.init(c.config))

    assert conn.status == 401
  end

  @tag event_history_limit: 2
  test "expired cursors expose recovery bounds without silently skipping history", c do
    {:ok, %{"workflow_id" => id}} = Loom.Client.submit(c.client, submission())
    {:ok, _} = Loom.Testing.await_status(c.instance, context("a"), id, :waiting_for_approval)

    assert {:error, %{status: 409, response: %{"error" => detail}}} =
             Loom.Client.events(c.client, id)

    assert detail["code"] == "cursor_expired"
    assert detail["oldest_cursor"] > 0
    assert detail["latest_cursor"] > detail["oldest_cursor"]
    assert {:ok, page} = Loom.Client.events(c.client, id, after_sequence: detail["oldest_cursor"])
    assert length(page["events"]) == 2
  end

  test "JSON null input survives the HTTP to native protocol boundary", c do
    command = %{submission() | "input" => %{"nested" => [nil, false, %{"value" => nil}]}}
    assert {:ok, %{"workflow_id" => id}} = Loom.Client.submit(c.client, command)

    assert {:ok, _} =
             Loom.Testing.await_status(c.instance, context("a"), id, :waiting_for_approval)

    assert_receive {:input_seen, %{"nested" => [:null, false, %{"value" => :null}]}}
    assert {:ok, snapshot} = Loom.Client.get(c.client, id)
    assert snapshot["parent_run"] == nil
    assert {:ok, %{"workflow_id" => ^id}} = Loom.Client.submit(c.client, command)

    deep = Enum.reduce(1..30, nil, fn _, acc -> [acc] end)
    assert {:error, %{status: 422}} = Loom.Client.submit(c.client, %{command | "input" => deep})
  end

  test "concurrent duplicate submissions converge on one run", c do
    replies =
      1..8
      |> Task.async_stream(fn _ -> Loom.Client.submit(c.client, submission()) end,
        max_concurrency: 8
      )
      |> Enum.map(fn {:ok, {:ok, reply}} -> reply end)

    assert length(Enum.uniq(replies)) == 1
    id = hd(replies)["workflow_id"]

    assert {:ok, _} =
             Loom.Testing.await_status(c.instance, context("a"), id, :waiting_for_approval)

    assert_receive {:executed, "a", "fixture.draft"}
    assert_receive {:executed, "a", "fixture.review"}
    refute_received {:executed, "a", _}
  end

  defp submission do
    %{
      "command_id" => "request-1",
      "workflow" => "draft-review",
      "version" => "1",
      "host_run_id" => "product-request",
      "input" => %{}
    }
  end

  defp context(application) do
    %{
      schema_version: 1,
      scope: %{application: application, tenant: "test", resource: "runs"},
      actor: %{id: application, authority_ref: application}
    }
  end

  defp wire(value), do: value |> Jason.encode!() |> Jason.decode!()
end
