# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.MultiScopeWorkerTest do
  # A worker credential may serve several exact scopes: it names one per call, the server checks
  # it was granted, and native policy still authorizes every call in that scope.
  use ExUnit.Case, async: false
  alias Loom.Client.Worker, as: W

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Local do
    def execute(e, _), do: Loom.Operation.result(e, :completed, %{"local" => true})
  end

  @a %{application: "app", tenant: "tenant-a", resource: "runs"}
  @b %{application: "app", tenant: "tenant-b", resource: "runs"}
  @c %{application: "app", tenant: "tenant-c", resource: "runs"}

  setup do
    fixture = Loom.Testing.fixture()
    remote = %{fixture | name: "remote", steps: [hd(fixture.steps)]}
    entry = %{module: Local, options: %{}, effect: :idempotent_mutation, dispatch: :remote}

    start_supervised!(
      {Loom,
       id: "multi-scope-#{System.unique_integer([:positive])}",
       name: __MODULE__.Instance,
       storage: Loom.ServerTestStorage.storage(),
       remote: %{max_outstanding: 8, recovery: :explicit},
       authorization: %{module: Policy, options: %{}},
       operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}}
    )

    definitions = %{{"remote", "1"} => remote}

    principals = %{
      "app-a" => principal(@a, [:application]),
      "app-b" => principal(@b, [:application]),
      "multi" => principal(@a, [:worker]) |> Map.put(:scopes, [@b]),
      "single" => principal(@a, [:worker]),
      "app-scopes" => principal(@a, [:application]) |> Map.put(:scopes, [@b])
    }

    server =
      start_supervised!(
        {Loom.Server,
         [
           instance: __MODULE__.Instance,
           workflows: definitions,
           http: [port: 0],
           authenticate: fn token ->
             case principals[token] do
               nil -> :error
               p -> {:ok, Map.put(p, :workflows, Map.keys(definitions))}
             end
           end
         ]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"
    client = fn token -> %{url: url, token: token} end
    %{client: client}
  end

  test "a multi-scope worker discovers every granted scope and works in the one it names", c do
    a = submit(c.client.("app-a"), "a-1")
    b = submit(c.client.("app-b"), "b-1")
    multi = c.client.("multi")

    attempts = eventually(fn -> discovered(multi, 2) end)
    by_workflow = Map.new(attempts, &{&1["workflow_id"], &1})
    assert by_workflow[a]["scope"] == json(@a)
    assert by_workflow[b]["scope"] == json(@b)

    identity = %{
      "workflow_id" => b,
      "attempt_id" => by_workflow[b]["attempt_id"],
      "claim_id" => "multi-b"
    }

    # Without naming tenant-b, the credential's own scope (tenant-a) cannot see that workflow.
    assert {:error, _} = W.claim(multi, identity)
    # A scope this credential was not granted is refused outright.
    assert code(W.claim(multi, Map.put(identity, "scope", json(@c)))) == "forbidden"

    scoped = Map.put(identity, "scope", json(@b))
    assert {:ok, claimed} = W.claim(multi, scoped)
    assert {:ok, ^claimed} = W.claim(multi, scoped)
    assert {:ok, _} = W.start(multi, scoped)

    assert {:ok, %{"cancel_requested" => false}} =
             W.heartbeat(multi, Map.put(scoped, "sequence", 1))

    done =
      Map.merge(scoped, %{
        "outcome" => "completed",
        "output" => %{"value" => "b"},
        "receipt_ref" => "receipt-b"
      })

    assert {:ok, receipt} = W.complete(multi, done)
    assert {:ok, ^receipt} = W.complete(multi, done)

    # Cursors are per scope: paging across scopes needs an explicit scope.
    assert code(W.discover(multi, Map.put(filters(), "after_id", "x"))) == "invalid_request"

    assert {:ok, %{"attempts" => only_a}} =
             W.discover(multi, Map.put(filters(), "scope", json(@a)))

    assert Enum.map(only_a, & &1["workflow_id"]) == [a]
  end

  test "a waiting multi-scope discovery is woken by work in any granted scope", c do
    multi = c.client.("multi")
    waiting = Task.async(fn -> W.discover(multi, Map.put(filters(), "wait_ms", 10_000)) end)
    Process.sleep(200)
    submitted = System.monotonic_time(:millisecond)
    b = submit(c.client.("app-b"), "b-wake")

    assert {:ok, %{"attempts" => [%{"workflow_id" => ^b, "scope" => scope}]}} =
             Task.await(waiting, 15_000)

    assert scope == json(@b)
    assert System.monotonic_time(:millisecond) - submitted < 800
  end

  test "a single-scope worker is unchanged and cannot reach another scope", c do
    a = submit(c.client.("app-a"), "a-2")
    _b = submit(c.client.("app-b"), "b-2")
    single = c.client.("single")

    attempts = eventually(fn -> discovered(single, 1) end)
    assert Enum.map(attempts, & &1["workflow_id"]) == [a]
    refute Map.has_key?(hd(attempts), "scope")

    assert code(W.discover(single, Map.put(filters(), "scope", json(@b)))) == "forbidden"

    assert {:ok, %{"attempts" => [_]}} = W.discover(single, Map.put(filters(), "scope", json(@a)))
  end

  test "only worker credentials may carry extra scopes" do
    refute Loom.Server.Access.valid?(principal(@a, [:application]) |> Map.put(:scopes, [@b]))
    refute Loom.Server.Access.valid?(principal(@a, [:worker]) |> Map.put(:scopes, []))
    refute Loom.Server.Access.valid?(principal(@a, [:worker]) |> Map.put(:scopes, [@b, @b]))

    refute Loom.Server.Access.valid?(
             principal(@a, [:worker])
             |> Map.put(:scopes, [%{tenant: "x"}])
           )

    assert Loom.Server.Access.valid?(principal(@a, [:worker]) |> Map.put(:scopes, [@b, @c]))
  end

  test "the credential file accepts scopes for workers only" do
    dir = Path.join(System.tmp_dir!(), "loom-cred-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    file = Path.join(dir, "credentials.json")

    row = fn token, roles, extra ->
      Map.merge(
        %{
          "token_sha256" => Base.encode16(:crypto.hash(:sha256, token), case: :lower),
          "scope" => json(@a),
          "actor" => %{"id" => "executor", "authority_ref" => "grant"},
          "roles" => roles,
          "workflows" => [["remote", "1"]]
        },
        extra
      )
    end

    worker_token = String.duplicate("w", 32)

    write = fn rows ->
      File.write!(file, Jason.encode!(%{"version" => 1, "credentials" => rows}))
    end

    write.([row.(worker_token, ["worker"], %{"scopes" => [json(@b)]})])

    assert {:ok, %{roles: [:worker], scopes: [@b]}} =
             Loom.Server.Credentials.authenticate(file, worker_token)

    write.([row.(worker_token, ["application"], %{"scopes" => [json(@b)]})])
    assert Loom.Server.Credentials.authenticate(file, worker_token) == :error
  end

  defp principal(scope, roles),
    do: %{
      context: %{
        schema_version: 1,
        scope: scope,
        actor: %{id: Enum.join(Enum.map(roles, &to_string/1)), authority_ref: "grant"}
      },
      roles: roles
    }

  defp submit(app, command) do
    {:ok, %{"workflow_id" => id}} =
      Loom.Client.submit(app, %{
        "command_id" => command,
        "host_run_id" => command,
        "workflow" => "remote",
        "version" => "1",
        "input" => %{"mode" => "normal"}
      })

    id
  end

  defp discovered(worker, n) do
    case W.discover(worker, filters()) do
      {:ok, %{"attempts" => attempts}} when length(attempts) >= n -> attempts
      _ -> false
    end
  end

  defp code({:error, %{response: %{"error" => %{"code" => code}}}}), do: code
  defp code(other), do: other

  defp filters, do: %{"operations" => [%{"operation" => "fixture.draft", "version" => "1"}]}
  defp json(scope), do: Map.new(scope, fn {k, v} -> {Atom.to_string(k), v} end)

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
