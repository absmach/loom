# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.ServerTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(action, context, resource, %{grants: grants}) do
      if :ets.lookup(grants, context.actor.authority_ref) == [{context.actor.authority_ref, true}] and
           not :ets.member(grants, {:deny, action, resource[:workflow_id]}),
         do: :allow,
         else: :deny
    end
  end

  defmodule Redactor do
    def redact(record, _),
      do: {:ok, %{record | text: String.replace(record.text, "secret", "[redacted]")}}
  end

  defmodule Operation do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      send(owner, {:executed, envelope.scope.application, envelope.operation})
      send(owner, {:input_seen, envelope.input["workflow"]})

      if envelope.input["workflow"]["evidence"] do
        {:ok, _} =
          Loom.Activity.emit(options, %{
            schema_version: 1,
            kind: :log,
            level: :info,
            text: "a secret"
          })

        {:ok, span} = Loom.Span.start(options, :tool, "fixture-tool")
        {:ok, _} = Loom.Span.finish(options, span)
      end

      if envelope.input["workflow"]["wait"] == true and envelope.operation == "fixture.draft" do
        send(owner, {:waiting, envelope.workflow_id, self(), envelope.attempt_id})
        receive do: (:finish -> :ok)
      end

      Loom.Operation.result(envelope, :completed, %{"value" => "deterministic"})
    end
  end

  setup tags do
    grants = :ets.new(:grants, [:public])
    :ets.insert(grants, [{"a", true}, {"b", true}])
    contexts = Map.new(["a", "b"], &{&1, context(&1)})
    entry = %{module: Operation, options: %{owner: self()}, effect: :read_only}

    instance_options = [
      id: "server-#{System.unique_integer([:positive])}",
      name: __MODULE__.Instance,
      storage: Loom.ServerTestStorage.storage(),
      event_history_limit: Map.get(tags, :event_history_limit, 10_000),
      activity: %{module: Redactor, options: %{}},
      authorization: %{module: Policy, options: %{grants: grants}},
      operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}
    ]

    instance = start_supervised!({Loom, instance_options})

    definition = Loom.Testing.fixture()

    definition =
      if tags[:encoded_step] do
        renamed = "draft/percent%2F"

        %{
          definition
          | steps:
              Enum.map(definition.steps, fn step ->
                step
                |> Map.update!(:id, fn id -> if id == "draft", do: renamed, else: id end)
                |> Map.update!(:dependencies, fn ids ->
                  Enum.map(ids, fn id ->
                    if id == "draft", do: renamed, else: id
                  end)
                end)
              end)
        }
      else
        definition
      end

    config = [
      instance: __MODULE__.Instance,
      workflows: %{{"draft-review", "1"} => definition},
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

    %{
      client: client,
      instance: instance,
      grants: grants,
      config: config,
      instance_options: instance_options
    }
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

  @tag :encoded_step
  test "attempt paths decode slash and literal percent identities exactly once", c do
    assert {:ok, %{"workflow_id" => id}} = Loom.Client.submit(c.client, submission())

    assert {:ok, _} =
             Loom.Testing.await_status(c.instance, context("a"), id, :waiting_for_approval)

    assert {:ok, page} = Loom.Client.attempts(c.client, id)
    row = Enum.find(page["rows"], &(&1["step"] == "draft/percent%2F"))
    attempt = row["attempt"]["attempt_id"]
    assert {:ok, evidence} = Loom.Client.attempt(c.client, id, "draft/percent%2F", attempt)
    assert evidence["operation"] == "fixture.draft"
    assert {:ok, _} = Loom.Client.activity(c.client, id, "draft/percent%2F", attempt)
    assert {:error, %{status: 404}} = Loom.Client.attempt(c.client, id, "draft/percent/", attempt)

    assert {:error, %{status: 404}} =
             Loom.Client.attempt(%{c.client | token: "b"}, id, "draft/percent%2F", attempt)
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

  test "run listing preserves scoped filtering, pagination and current per-run authority", c do
    ids =
      for n <- 1..3 do
        {:ok, %{"workflow_id" => id}} =
          Loom.Client.submit(c.client, %{submission() | "command_id" => "listed-#{n}"})

        {:ok, _} = Loom.Testing.await_status(c.instance, context("a"), id, :waiting_for_approval)
        id
      end

    {:ok, %{"workflow_id" => hidden}} = Loom.Client.submit(%{c.client | token: "b"}, submission())
    assert {:ok, page} = Loom.Client.list(c.client, limit: 1, status: :waiting_for_approval)
    assert length(page["workflows"]) == 1
    assert hd(page["workflows"])["workflow_id"] == Enum.min(ids)
    assert {:ok, next} = Loom.Client.list(c.client, after_id: page["next_cursor"], limit: 100)
    assert Enum.map(page["workflows"] ++ next["workflows"], & &1["workflow_id"]) == Enum.sort(ids)
    refute Enum.any?(next["workflows"], &(&1["workflow_id"] == hidden))

    :ets.insert(c.grants, {{:deny, :read, hd(ids)}, true})

    assert {:ok, allowed} =
             Loom.Client.list(c.client, include_usage: true, include_execution: true)

    assert length(allowed["workflows"]) == 2
    refute Enum.any?(allowed["workflows"], &(&1["workflow_id"] == hd(ids)))
    assert Map.has_key?(allowed["aggregate"], "usage")
    assert Map.has_key?(allowed["aggregate"], "execution")

    assert {:ok, newest} = Loom.Client.list(c.client, order: :created_desc, limit: 1)

    assert {:ok, _} =
             Loom.Client.list(c.client,
               order: :created_desc,
               limit: 1,
               cursor: newest["next_cursor"]
             )

    assert {:error, %{status: 422, response: %{"error" => %{"code" => "invalid_cursor"}}}} =
             Loom.Client.list(c.client,
               order: :created_desc,
               limit: 1,
               cursor: newest["next_cursor"],
               search: "changed-filter"
             )

    assert {:error, %{status: 422}} = Loom.Client.list(c.client, scan_limit: 1)
    :ets.insert(c.grants, {{:deny, :list, nil}, true})
    assert {:error, %{status: 403}} = Loom.Client.list(c.client)
  end

  test "attempt history and retained evidence preserve identity, redaction and cursor semantics",
       c do
    {:ok, %{"workflow_id" => id}} =
      Loom.Client.submit(c.client, %{submission() | "input" => %{"evidence" => true}})

    {:ok, _} = Loom.Testing.await_status(c.instance, context("a"), id, :waiting_for_approval)
    assert {:ok, page} = Loom.Client.attempts(c.client, id, limit: 1)
    [row] = page["rows"]
    attempt = row["attempt"]["attempt_id"]
    assert row["step"] == "draft"
    assert {:ok, next} = Loom.Client.attempts(c.client, id, limit: 1, cursor: page["next_cursor"])
    assert hd(next["rows"])["step"] == "review"

    assert {:error, %{status: 422, response: %{"error" => %{"code" => "invalid_cursor"}}}} =
             Loom.Client.attempts(c.client, id, limit: 2, cursor: page["next_cursor"])

    assert {:ok, timeline} = Loom.Client.attempts(c.client, id, include_waits: true)
    assert timeline["include_waits"]

    assert {:ok, evidence} = Loom.Client.attempt(c.client, id, "draft", attempt)
    assert evidence["output"] == %{"value" => "deterministic"}
    assert {:error, %{status: 404}} = Loom.Client.attempt(c.client, id, "review", attempt)
    assert {:error, %{status: 404}} = Loom.Client.attempt(c.client, "other-run", "draft", attempt)

    assert {:ok, activity} = Loom.Client.activity(c.client, id, "draft", attempt, limit: 1)
    assert hd(activity["entries"])["text"] == "a [redacted]"

    assert {:ok, activity_next} =
             Loom.Client.activity(c.client, id, "draft", attempt,
               after_sequence: activity["next_cursor"]
             )

    assert Enum.all?(activity_next["entries"], &(&1["sequence"] > activity["next_cursor"]))
    assert {:ok, spans} = Loom.Client.spans(c.client, id, "draft", attempt)
    assert [%{"name" => "fixture-tool", "status" => "completed"}] = spans["spans"]
    assert {:ok, children} = Loom.Client.child_runs(c.client, id, "draft", attempt)
    assert children["child_runs"] == []

    readers = [
      fn client -> Loom.Client.attempts(client, id) end,
      fn client -> Loom.Client.attempt(client, id, "draft", attempt) end,
      fn client -> Loom.Client.activity(client, id, "draft", attempt) end,
      fn client -> Loom.Client.spans(client, id, "draft", attempt) end,
      fn client -> Loom.Client.child_runs(client, id, "draft", attempt) end
    ]

    for read <- readers, do: assert({:error, %{status: 404}} = read.(%{c.client | token: "b"}))
    :ets.insert(c.grants, {"a", false})
    for read <- readers, do: assert({:error, %{status: 403}} = read.(c.client))
  end

  test "declared children are returned with independently authorized visibility", c do
    {:ok, %{"workflow_id" => id}} =
      Loom.Client.submit(c.client, %{submission() | "input" => %{"wait" => true}})

    assert_receive {:waiting, ^id, worker, attempt}, 5000
    {:ok, initial_history} = Loom.Client.attempts(c.client, id, limit: 1)
    parent = %{workflow_id: id, step_id: "draft", attempt_id: attempt}
    command = Loom.Workflow.submission(Loom.Testing.fixture(), "child", "child", %{})
    {:ok, %{workflow_id: child}} = Loom.submit_child(c.instance, context("a"), command, parent)
    assert {:ok, page} = Loom.Client.child_runs(c.client, id, "draft", attempt)
    assert [%{"workflow_id" => ^child}] = page["child_runs"]
    :ets.insert(c.grants, {{:deny, :read, child}, true})
    assert {:ok, hidden} = Loom.Client.child_runs(c.client, id, "draft", attempt)
    assert [%{"ordinal" => 1, "availability" => "unavailable"}] == hidden["child_runs"]
    send(worker, :finish)

    assert {:ok, _} =
             Loom.Testing.await_status(c.instance, context("a"), id, :waiting_for_approval)

    assert {:error, %{status: 409, response: %{"error" => %{"code" => "stale_cursor"}}}} =
             Loom.Client.attempts(c.client, id, limit: 1, cursor: initial_history["next_cursor"])
  end

  test "query parsing rejects ambiguity and returns bounded validation details", c do
    for raw <- [
          "limit=1&%6cimit=2",
          "search=%ZZ",
          "search=%FF",
          "limit[]=1",
          String.duplicate("x", 8193)
        ] do
      conn = Plug.Test.conn(:get, "/v1/runs")
      conn = %{conn | query_string: raw}

      conn =
        conn
        |> Plug.Conn.put_req_header("authorization", "Bearer a")
        |> Loom.Server.Router.call(Loom.Server.Router.init(c.config))

      assert conn.status == 422
    end

    for options <- [
          [scope: "other"],
          [limit: 1, limit: 2],
          [include_usage: "yes"],
          [order: "invented"],
          [limit: "+1"],
          [limit: "1.0"],
          [limit: 101],
          [search: String.duplicate("a", 257)]
        ] do
      assert {:error, %{status: 422, response: %{"error" => detail}}} =
               Loom.Client.list(c.client, options)

      assert detail["code"] == "invalid_request"
      assert is_list(detail["path"])
      assert is_binary(detail["reason"])
    end

    assert {:error, %{response: %{"error" => %{"reason" => "duplicate_parameter"}}}} =
             Loom.Client.events(c.client, "any", limit: 1, limit: 2)

    assert {:error, %{status: 422}} = Loom.Client.attempts(c.client, "any", include_waits: "1")

    assert {:error, %{status: 422}} =
             Loom.Client.spans(c.client, "any", "draft", "any", limit: 65)

    assert {:error, %{status: 422, response: %{"error" => detail}}} =
             Loom.Client.list(c.client, created_from_unix_ms: 100)

    assert detail["code"] == "invalid_input"
    assert detail["reason"] == "incomplete_time_range"
  end

  @tag :postgres
  test "HTTP evidence and submission receipts survive a PostgreSQL instance restart", c do
    {:ok, %{"workflow_id" => id}} =
      Loom.Client.submit(c.client, %{submission() | "input" => %{"evidence" => true}})

    {:ok, _} = Loom.Testing.await_status(c.instance, context("a"), id, :waiting_for_approval)
    {:ok, before} = Loom.Client.attempts(c.client, id)
    attempt = hd(before["rows"])["attempt"]["attempt_id"]
    {:ok, spans} = Loom.Client.spans(c.client, id, "draft", attempt)
    stop_supervised!({Loom.Instance, c.instance_options[:id]})
    start_supervised!({Loom, c.instance_options})
    assert {:ok, after_restart} = Loom.Client.attempts(c.client, id)
    assert after_restart["rows"] == before["rows"]
    assert {:ok, ^spans} = Loom.Client.spans(c.client, id, "draft", attempt)

    assert {:ok, %{"workflow_id" => ^id}} =
             Loom.Client.submit(c.client, %{submission() | "input" => %{"evidence" => true}})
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
