# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.FlowHttpTest do
  # Submission priority and flow-control errors over HTTP, and priority-ordered
  # remote worker discovery.
  use ExUnit.Case, async: false
  alias Loom.Client.Worker, as: W

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Local do
    def execute(e, _), do: Loom.Operation.result(e, :completed, %{})
  end

  @scope %{application: "app", tenant: "tenant", resource: "runs"}

  setup do
    fixture = Loom.Testing.fixture()
    remote = %{fixture | name: "remote", steps: [hd(fixture.steps)]}

    single =
      Loom.Workflow.new("single",
        definition_version: "1",
        policy_version: "1",
        limits: fixture.limits,
        flow: Loom.Workflow.flow(["k"], max_running: 1, strategy: :cancel_newest)
      )
      |> Loom.Workflow.wait("hold", "go", 60_000)

    entry = %{module: Local, options: %{}, effect: :idempotent_mutation, dispatch: :remote}

    start_supervised!(
      {Loom,
       id: "flow-http-#{System.unique_integer([:positive])}",
       name: __MODULE__.Instance,
       storage: Loom.ServerTestStorage.storage(),
       remote: %{max_outstanding: 8, recovery: :explicit},
       authorization: %{module: Policy, options: %{}},
       operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}}
    )

    definitions = %{{"remote", "1"} => remote, {"single", "1"} => single}

    server =
      start_supervised!(
        {Loom.Server,
         [
           instance: __MODULE__.Instance,
           workflows: definitions,
           http: [port: 0],
           authenticate: fn
             "app" -> {:ok, principal([:application], Map.keys(definitions))}
             "worker" -> {:ok, principal([:worker], Map.keys(definitions))}
             _ -> :error
           end
         ]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"
    %{app: %{url: url, token: "app"}, worker: %{url: url, token: "worker"}}
  end

  test "workers discover higher-priority attempts first", c do
    low = submit(c.app, "remote", "low", %{}, "low")
    normal = submit(c.app, "remote", "normal", %{})
    critical = submit(c.app, "remote", "critical", %{}, "critical")

    attempts = eventually(fn -> discovered(c.worker, 3) end)
    assert Enum.map(attempts, & &1["workflow_id"]) == [critical, normal, low]

    assert {:error, %{status: 422}} =
             Loom.Client.submit(
               c.app,
               body("remote", "bad", %{}) |> Map.put("priority", "urgent")
             )
  end

  test "a flow limit rejects with 409 under cancel_newest", c do
    _ = submit(c.app, "single", "s1", %{"k" => 1})

    assert {:error, %{status: 409, response: %{"error" => %{"code" => "flow_limit_reached"}}}} =
             Loom.Client.submit(c.app, body("single", "s2", %{"k" => 1}))

    assert is_binary(submit(c.app, "single", "s3", %{"k" => 2}))
  end

  test "bulk submission accepts and rejects items independently", c do
    assert {:ok, %{"runs" => runs}} =
             Loom.Client.submit_many(c.app, [
               body("remote", "b1", %{}),
               body("missing", "b2", %{}),
               body("single", "b3", %{"k" => 9}),
               body("single", "b4", %{"k" => 9})
             ])

    assert [
             %{"command_id" => "b1", "status" => "accepted", "workflow_id" => _},
             %{"command_id" => "b2", "status" => "rejected", "error" => %{"code" => "forbidden"}},
             %{"command_id" => "b3", "status" => "accepted"},
             %{
               "command_id" => "b4",
               "status" => "rejected",
               "error" => %{"code" => "flow_limit_reached"}
             }
           ] = runs

    assert {:error, %{status: 422}} = Loom.Client.submit_many(c.app, [])
  end

  test "a run is replayed over HTTP", c do
    {:ok, %{"workflow_id" => id}} = Loom.Client.submit(c.app, body("remote", "rp1", %{"x" => 1}))
    {:ok, %{"workflow_id" => again}} = Loom.Client.replay(c.app, id, %{"command_id" => "rp2"})
    {:ok, run} = Loom.Client.get(c.app, again)
    assert run["replayed_from"] == id

    assert {:error, %{status: 422}} =
             Loom.Client.replay(c.app, id, %{"command_id" => "rp3", "x" => 1})
  end

  test "a waiting discovery answers as soon as an attempt is queued", c do
    filters = %{"operations" => [%{"operation" => "fixture.draft", "version" => "1"}]}

    # Nothing to claim: the wait runs out and returns an empty page.
    started = System.monotonic_time(:millisecond)

    assert {:ok, %{"attempts" => []}} =
             W.discover(c.worker, Map.put(filters, "wait_ms", 300))

    assert System.monotonic_time(:millisecond) - started >= 300

    # Work submitted while the worker waits wakes it at once, well before the
    # one-second recheck.
    waiting = Task.async(fn -> W.discover(c.worker, Map.put(filters, "wait_ms", 10_000)) end)
    Process.sleep(200)
    submitted = System.monotonic_time(:millisecond)
    id = submit(c.app, "remote", "wake", %{})
    assert {:ok, %{"attempts" => [%{"workflow_id" => ^id}]}} = Task.await(waiting, 15_000)
    assert System.monotonic_time(:millisecond) - submitted < 800

    assert {:error, %{status: 422}} = W.discover(c.worker, Map.put(filters, "wait_ms", 25_001))
  end

  test "virtual-time routes exist only on a development server", c do
    assert {:error, %{status: 404}} = Loom.Client.Dev.time(c.app)
    assert {:error, %{status: 404}} = Loom.Client.Dev.advance_time(c.app, 1)
  end

  test "rewind is checked over HTTP", c do
    {:ok, %{"workflow_id" => id}} = Loom.Client.submit(c.app, body("remote", "rw1", %{}))

    # The run is still active, so there is nothing to rewind yet.
    assert {:error, %{status: 409, response: %{"error" => %{"code" => "run_not_finished"}}}} =
             Loom.Client.rewind(c.app, id, %{"command_id" => "rw2", "step_id" => "draft"})

    assert {:error, %{status: 422}} = Loom.Client.rewind(c.app, id, %{"command_id" => "rw3"})

    assert {:error, %{status: 422}} =
             Loom.Client.rewind(c.app, id, %{
               "command_id" => "rw4",
               "step_id" => "draft",
               "journal" => "maybe"
             })

    assert {:error, %{status: 422}} =
             Loom.Client.rewind(c.app, id, %{
               "command_id" => "rw5",
               "step_id" => "draft",
               "allow_active" => "yes"
             })

    # Opting in forks it: the new run says where and when it came from.
    assert {:ok, %{"workflow_id" => fork, "rerun_steps" => ["draft"]}} =
             Loom.Client.rewind(c.app, id, %{
               "command_id" => "rw6",
               "step_id" => "draft",
               "allow_active" => true
             })

    {:ok,
     %{"rewound_from" => %{"workflow_id" => ^id, "step_id" => "draft", "forked_at_unix_ms" => at}}} =
      Loom.Client.get(c.app, fork)

    assert is_integer(at)

    # The same over the fork route, which takes no allow_active of its own.
    assert {:ok, %{"workflow_id" => _}} =
             Loom.Client.fork(c.app, id, %{"command_id" => "rw7", "step_id" => "draft"})

    assert {:error, %{status: 422}} =
             Loom.Client.fork(c.app, id, %{
               "command_id" => "rw8",
               "step_id" => "draft",
               "allow_active" => false
             })
  end

  test "runs are searched by input and metadata over HTTP", c do
    {:ok, %{"workflow_id" => a}} = Loom.Client.submit(c.app, body("remote", "sa1", %{"x" => 1}))
    {:ok, %{"workflow_id" => b}} = Loom.Client.submit(c.app, body("remote", "sa2", %{"x" => 2}))

    {:ok, _} =
      Loom.Client.update_metadata(c.app, b, [
        %{"op" => "set", "key" => "stage", "value" => "review"}
      ])

    ids = fn where ->
      {:ok, %{"workflows" => runs}} = Loom.Client.list(c.app, where: where, limit: 100)
      Enum.map(runs, & &1["workflow_id"])
    end

    assert ids.([%{"path" => ["input", "x"], "equals" => 1}]) == [a]
    assert ids.([%{"path" => ["metadata", "stage"], "in" => ["review", "done"]}]) == [b]

    assert Enum.sort(
             ids.([
               %{
                 "any_of" => [
                   %{"path" => ["input", "x"], "equals" => 1},
                   %{"path" => ["metadata", "stage"], "equals" => "review"}
                 ]
               }
             ])
           ) == Enum.sort([a, b])

    assert {:error, %{status: 422}} =
             Loom.Client.list(c.app, where: [%{"path" => ["name"], "equals" => "x"}])

    assert {:error, %{status: 422}} = Loom.Client.list(c.app, where: [%{"field" => "x"}])
  end

  test "runs submitted with tags are listed by tag", c do
    tagged = Map.put(body("remote", "t1", %{}), "tags", ["customer:acme"])
    {:ok, %{"workflow_id" => id}} = Loom.Client.submit(c.app, tagged)
    {:ok, run} = Loom.Client.get(c.app, id)
    assert run["tags"] == ["customer:acme"]
    {:ok, %{"workflows" => [listed]}} = Loom.Client.list(c.app, tag: "customer:acme")
    assert listed["workflow_id"] == id

    assert {:error, %{status: 422}} =
             Loom.Client.submit(c.app, Map.put(body("remote", "t2", %{}), "tags", [1]))
  end

  defp body(workflow, command, input),
    do: %{
      "command_id" => command,
      "host_run_id" => command,
      "workflow" => workflow,
      "version" => "1",
      "input" => input
    }

  defp submit(app, workflow, command, input, priority \\ nil) do
    b = body(workflow, command, input)
    b = if priority, do: Map.put(b, "priority", priority), else: b
    {:ok, %{"workflow_id" => id}} = Loom.Client.submit(app, b)
    id
  end

  defp principal(roles, workflows),
    do: %{
      scope: @scope,
      context: %{
        schema_version: 1,
        scope: @scope,
        actor: %{id: Enum.join(Enum.map(roles, &to_string/1)), authority_ref: "grant"}
      },
      roles: roles,
      workflows: workflows
    }

  defp discovered(worker, n) do
    filters = %{"operations" => [%{"operation" => "fixture.draft", "version" => "1"}]}

    case W.discover(worker, filters) do
      {:ok, %{"attempts" => attempts}} when length(attempts) >= n -> attempts
      _ -> false
    end
  end

  defp eventually(fun, tries \\ 100) do
    case fun.() do
      false when tries > 0 ->
        Process.sleep(50)
        eventually(fun, tries - 1)

      false ->
        flunk("condition not met")

      value ->
        value
    end
  end
end
