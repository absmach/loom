# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.InboxHttpTest do
  # A remote worker's step receives messages sent with POST /v1/runs/:run/messages:
  # one queued before it receives, one that wakes it while it waits.
  use ExUnit.Case, async: false
  alias Loom.Client.Worker, as: W

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule NeverExecute do
    def execute(_, _), do: raise("remote dispatch invoked local executor")
  end

  setup do
    start_supervised!(
      {Loom,
       id: "inbox-http-#{System.unique_integer([:positive])}",
       name: __MODULE__.Instance,
       storage: Loom.ServerTestStorage.storage(),
       authorization: %{module: Policy, options: %{}},
       operations: %{
         {"agent.chat", "1"} => %{
           module: NeverExecute,
           options: %{},
           effect: :read_only,
           dispatch: :remote,
           journaled: true
         }
       }}
    )

    definition =
      Loom.Workflow.new("chat",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 2,
          max_attempts: 3,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("agent", "agent.chat", "1")

    server =
      start_supervised!(
        {Loom.Server,
         instance: __MODULE__.Instance,
         workflows: %{{"chat", "1"} => definition},
         http: [port: 0],
         authenticate: fn token ->
           {:ok,
            %{
              context: %{
                schema_version: 1,
                scope: %{tenant: "test", application: "app", resource: "runs"},
                actor: %{id: token, authority_ref: token}
              },
              workflows: [{"chat", "1"}],
              roles: if(token == "app", do: [:application], else: [:worker])
            }}
         end}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    app = %{url: "http://127.0.0.1:#{port}", token: "app"}
    %{app: app, worker: %{app | token: "worker"}}
  end

  defp attempt(c, run, generation) do
    a =
      eventually(fn ->
        case W.pending(c.worker, %{"workflow_id" => run}) do
          {:ok, %{"attempts" => [a | _]}} -> a
          _ -> false
        end
      end)

    identity = %{
      "workflow_id" => run,
      "attempt_id" => a["attempt_id"],
      "claim_id" => "claim-" <> a["attempt_id"]
    }

    assert {:ok, %{"envelope" => %{"generation" => ^generation}}} = W.claim(c.worker, identity)
    assert {:ok, _} = W.start(c.worker, identity)
    identity
  end

  defp receive_message(c, identity, key) do
    {:ok, reply} =
      W.journal_begin(
        c.worker,
        Map.merge(identity, %{"key" => key, "kind" => "receive", "timeout_ms" => 60_000})
      )

    reply
  end

  test "message-with-start starts the key's run once and then messages it", c do
    body = %{
      "key" => "conv-1",
      "workflow" => "chat",
      "version" => "1",
      "host_run_id" => "conv-1",
      "input" => %{},
      "message_id" => "w1",
      "value" => %{"text" => "hi"}
    }

    assert {:ok, %{"workflow_id" => run, "started" => true, "generation" => 1, "sequence" => 1}} =
             Loom.Client.message_with_start(c.app, body)

    assert {:ok, %{"workflow_id" => ^run, "started" => false, "sequence" => 2}} =
             Loom.Client.message_with_start(c.app, %{body | "message_id" => "w2"})

    identity = attempt(c, run, 1)

    assert %{"state" => "completed", "result" => %{"value" => %{"text" => "hi"}}} =
             receive_message(c, identity, "m1")

    assert {:error, %{status: 422}} =
             Loom.Client.message_with_start(c.app, Map.delete(body, "key"))

    assert {:error, %{status: 403}} =
             Loom.Client.message_with_start(c.app, %{body | "workflow" => "unknown"})
  end

  test "a query reaches the worker running the step and returns its answer", c do
    {:ok, %{"workflow_id" => run}} =
      Loom.Client.submit(c.app, %{
        "command_id" => "q-run",
        "host_run_id" => "q-run",
        "workflow" => "chat",
        "version" => "1",
        "input" => %{}
      })

    # Not running anywhere yet: nothing to ask.
    assert {:error, %{status: 409, response: %{"error" => %{"code" => "query_unavailable"}}}} =
             Loom.Client.query(c.app, run, %{"name" => "progress"})

    identity = attempt(c, run, 1)

    asking =
      Task.async(fn ->
        Loom.Client.query(c.app, run, %{"name" => "progress", "args" => %{"detail" => true}})
      end)

    assert {:ok,
            %{
              "queries" => [
                %{"query_id" => qid, "name" => "progress", "args" => %{"detail" => true}}
              ]
            }} =
             eventually(fn ->
               case W.queries(c.worker, %{"attempts" => [identity], "wait_ms" => 2_000}) do
                 {:ok, %{"queries" => [_]}} = found -> found
                 _ -> false
               end
             end)

    assert {:ok, %{"answered" => true}} =
             W.query_answer(
               c.worker,
               Map.merge(identity, %{"query_id" => qid, "result" => %{"turn" => 3}})
             )

    assert {:ok, %{"result" => %{"turn" => 3}}} = Task.await(asking, 10_000)
    # Answered queries are gone from the poll.
    assert {:ok, %{"queries" => []}} =
             W.queries(c.worker, %{"attempts" => [identity], "wait_ms" => 0})

    unknown = Task.async(fn -> Loom.Client.query(c.app, run, %{"name" => "nope"}) end)

    {:ok, %{"queries" => [%{"query_id" => q2}]}} =
      eventually(fn ->
        case W.queries(c.worker, %{"attempts" => [identity], "wait_ms" => 2_000}) do
          {:ok, %{"queries" => [_]}} = found -> found
          _ -> false
        end
      end)

    {:ok, _} =
      W.query_answer(
        c.worker,
        Map.merge(identity, %{"query_id" => q2, "error" => "unknown_query"})
      )

    assert {:error, %{status: 404}} = Task.await(unknown, 10_000)

    # A worker that never answers lets the query time out.
    assert {:error, %{status: 504}} =
             Loom.Client.query(c.app, run, %{"name" => "progress", "timeout_ms" => 300})

    # Another worker cannot poll this attempt.
    assert {:error, %{status: 403}} =
             W.queries(%{c.worker | token: "other"}, %{"attempts" => [identity], "wait_ms" => 0})
  end

  test "a remote step receives queued and later messages in order", c do
    {:ok, %{"workflow_id" => run}} =
      Loom.Client.submit(c.app, %{
        "command_id" => "chat",
        "host_run_id" => "chat",
        "workflow" => "chat",
        "version" => "1",
        "input" => %{}
      })

    assert {:ok, %{"sequence" => 1}} =
             Loom.Client.send_message(c.app, run, %{"message_id" => "a", "value" => "hi"})

    first = attempt(c, run, 1)

    assert %{"state" => "completed", "result" => %{"value" => "hi"}} =
             receive_message(c, first, "m1")

    assert %{"state" => "yield"} = receive_message(c, first, "m2")

    {:ok, _} =
      W.complete(
        c.worker,
        Map.merge(first, %{
          "outcome" => "yielded",
          "output" => nil,
          "receipt_ref" => "loom:yield:m2"
        })
      )

    eventually(fn ->
      {:ok, r} = Loom.Client.get(c.app, run)
      hd(r["steps"])["status"] == "waiting_signal"
    end)

    assert {:ok, %{"sequence" => 2}} =
             Loom.Client.send_message(c.app, run, %{"message_id" => "b", "value" => "bye"})

    second = attempt(c, run, 2)

    assert %{"state" => "completed", "result" => %{"value" => "hi"}} =
             receive_message(c, second, "m1")

    assert %{"state" => "completed", "result" => %{"value" => "bye", "sequence" => 2}} =
             receive_message(c, second, "m2")

    {:ok, _} =
      W.complete(
        c.worker,
        Map.merge(second, %{
          "outcome" => "completed",
          "output" => %{"done" => true},
          "receipt_ref" => "r"
        })
      )

    eventually(fn ->
      {:ok, r} = Loom.Client.get(c.app, run)
      r["status"] == "completed"
    end)

    assert {:error, %{status: 422}} =
             Loom.Client.send_message(c.app, run, %{"message_id" => "c", "value" => 1})
  end

  defp submit(c, id) do
    {:ok, %{"workflow_id" => run}} =
      Loom.Client.submit(c.app, %{
        "command_id" => id,
        "host_run_id" => id,
        "workflow" => "chat",
        "version" => "1",
        "input" => %{}
      })

    run
  end

  defp yield(c, identity, key),
    do:
      {:ok, _} =
        W.complete(
          c.worker,
          Map.merge(identity, %{
            "outcome" => "yielded",
            "output" => nil,
            "receipt_ref" => "loom:yield:" <> key
          })
        )

  # Sent or published after the step recorded its wait but before its attempt
  # ended: the step takes it when it pauses and resumes at once.
  test "a message or event arriving while the attempt ends is not lost", c do
    run = submit(c, "race-message")
    first = attempt(c, run, 1)
    assert %{"state" => "yield"} = receive_message(c, first, "m1")
    {:ok, _} = Loom.Client.send_message(c.app, run, %{"message_id" => "a", "value" => "early"})
    yield(c, first, "m1")
    second = attempt(c, run, 2)

    assert %{"state" => "completed", "result" => %{"value" => "early"}} =
             receive_message(c, second, "m1")

    run = submit(c, "race-event")
    first = attempt(c, run, 1)

    {:ok, %{"state" => "yield"}} =
      W.journal_begin(
        c.worker,
        Map.merge(first, %{
          "key" => "e1",
          "kind" => "event",
          "event_type" => "paid",
          "filter" => [],
          "timeout_ms" => 60_000
        })
      )

    {:ok, _} =
      Loom.Client.publish_event(c.app, %{
        "event_id" => "p1",
        "type" => "paid",
        "payload" => %{"n" => 1}
      })

    # A second matching event does not replace the held one.
    {:ok, _} =
      Loom.Client.publish_event(c.app, %{
        "event_id" => "p2",
        "type" => "paid",
        "payload" => %{"n" => 2}
      })

    yield(c, first, "e1")
    second = attempt(c, run, 2)

    assert {:ok, %{"state" => "completed", "result" => %{"payload" => %{"n" => 1}}}} =
             W.journal_begin(
               c.worker,
               Map.merge(second, %{
                 "key" => "e1",
                 "kind" => "event",
                 "event_type" => "paid",
                 "filter" => [],
                 "timeout_ms" => 60_000
               })
             )
  end

  test "a remote step and the application update run metadata", c do
    run = submit(c, "metadata")
    first = attempt(c, run, 1)

    assert {:ok, %{"metadata" => %{"phase" => "fetching", "done" => nil}}} =
             W.metadata(
               c.worker,
               Map.merge(first, %{
                 "updates" => [
                   %{"op" => "set", "key" => "phase", "value" => "fetching"},
                   %{"op" => "set", "key" => "done", "value" => nil}
                 ]
               })
             )

    assert {:ok, %{"metadata" => %{"phase" => "fetching"} = m}} =
             Loom.Client.update_metadata(c.app, run, [%{"op" => "delete", "key" => "done"}])

    refute Map.has_key?(m, "done")
    assert {:ok, %{"metadata" => %{"phase" => "fetching"}}} = Loom.Client.get(c.app, run)

    assert {:error, %{status: 422}} =
             Loom.Client.update_metadata(c.app, run, [%{"op" => "rename", "key" => "phase"}])
  end

  test "a remote step sleeps until an absolute time", c do
    run = submit(c, "sleep-until")
    first = attempt(c, run, 1)
    at = System.system_time(:millisecond) + 100

    assert {:ok, %{"state" => "yield"}} =
             W.journal_begin(
               c.worker,
               Map.merge(first, %{"key" => "s", "kind" => "sleep", "until_unix_ms" => at})
             )

    yield(c, first, "s")
    second = attempt(c, run, 2)

    assert {:ok, %{"state" => "completed"}} =
             W.journal_begin(
               c.worker,
               Map.merge(second, %{"key" => "s", "kind" => "sleep", "until_unix_ms" => at})
             )
  end

  defp eventually(fun, tries \\ 300)
  defp eventually(_, 0), do: flunk("condition timed out")

  defp eventually(fun, tries) do
    case fun.() do
      falsy when falsy in [false, nil] ->
        Process.sleep(20)
        eventually(fun, tries - 1)

      value ->
        value
    end
  end
end
