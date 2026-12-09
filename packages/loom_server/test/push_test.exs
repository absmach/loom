# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.PushTest do
  # Loom invokes an HTTP endpoint per remote attempt. The test endpoint verifies
  # the Standard Webhooks signature itself and calls back with the attempt token.
  use ExUnit.Case, async: false
  alias Loom.Client.Worker, as: W

  @secret "loom-push-test-secret-0123456789"
  # Test certificates use RSA: the generator's default keys do not negotiate here.
  @rsa {:rsa, 2048, 65537}
  @scope %{application: "app", tenant: "tenant", resource: "runs"}
  @limits %{
    max_steps: 2,
    max_attempts: 3,
    max_duration_ms: 60_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Never do
    def execute(_, _), do: raise("remote dispatch ran a local executor")
  end

  # The function: verifies the request, then behaves as `mode` says.
  defmodule Function do
    import Plug.Conn
    @behaviour Plug
    def init(opts), do: opts

    def call(conn, %{test: test, secret: secret, mode: mode}) do
      {:ok, body, conn} = read_body(conn)
      [id] = get_req_header(conn, "webhook-id")
      [ts] = get_req_header(conn, "webhook-timestamp")
      ["v1," <> sig] = get_req_header(conn, "webhook-signature")
      expected = :crypto.mac(:hmac, :sha256, secret, "#{id}.#{ts}.#{body}") |> Base.encode64()
      request = Jason.decode!(body)
      send(test, {:invoked, request, sig == expected})
      client = %{url: request["callback_url"], token: request["token"]}
      identity = request["identity"]

      case mode.(request, client, identity) do
        {:ok, completion} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(completion))

        {:status, status} ->
          send_resp(conn, status, "")

        {:status, status, headers} ->
          Enum.reduce(headers, conn, fn {k, v}, c -> put_resp_header(c, k, v) end)
          |> send_resp(status, "")

        {:raw, body} ->
          conn |> put_resp_content_type("application/json") |> send_resp(200, body)

        {:raw, status, body} ->
          send_resp(conn, status, body)
      end
    end
  end

  setup do
    entry = %{module: Never, options: %{}, effect: :read_only, dispatch: :remote, journaled: true}

    start_supervised!(
      {Loom,
       id: "push-#{System.unique_integer([:positive])}",
       name: __MODULE__.Instance,
       storage: Loom.ServerTestStorage.storage(),
       remote: %{max_outstanding: 16, recovery: :explicit},
       authorization: %{module: Policy, options: %{}},
       operations: %{{"push.agent", "1"} => entry}}
    )

    :ok
  end

  defp context(actor),
    do: %{schema_version: 1, scope: @scope, actor: %{id: actor, authority_ref: "grant"}}

  defp definition,
    do:
      Loom.Workflow.new("pushed", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("agent", "push.agent", "1")

  # Starts the function on `port` (0 for any) and returns its port.
  defp function(mode, port \\ 0, tls \\ []) do
    pid =
      start_supervised!(
        {Bandit,
         [
           plug: {Function, %{test: self(), secret: @secret, mode: mode}},
           ip: {127, 0, 0, 1},
           port: port
         ] ++ tls},
        id: {:function, System.unique_integer()}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    port
  end

  defp server(port, options \\ []) do
    pid =
      start_supervised!(
        {Loom.Server,
         [
           instance: __MODULE__.Instance,
           workflows: %{{"pushed", "1"} => definition()},
           http: [port: 0],
           authenticate: fn
             "app" ->
               {:ok,
                %{context: context("app"), workflows: [{"pushed", "1"}], roles: [:application]}}

             _ ->
               :error
           end,
           push: [
             Map.merge(
               %{
                 name: "fn",
                 url: "http://127.0.0.1:#{port}/loom",
                 secret: @secret,
                 context: context("push:fn"),
                 operations: [{"push.agent", "1"}],
                 timeout_ms: 10_000
               },
               Map.new(options)
             )
           ]
         ]}
      )

    Process.put(:server_pid, pid)
    {:ok, {_, loom}} = ThousandIsland.listener_info(Loom.Server.listener(pid))
    %{url: "http://127.0.0.1:#{loom}", token: "app"}
  end

  defp server_pid, do: Process.get(:server_pid)

  defp submit(app, id) do
    {:ok, %{"workflow_id" => run}} =
      Loom.Client.submit(app, %{
        "command_id" => id,
        "host_run_id" => id,
        "workflow" => "pushed",
        "version" => "1",
        "input" => %{"q" => id}
      })

    run
  end

  defp await(app, run, status, tries \\ 200) do
    {:ok, current} = Loom.Client.get(app, run)

    cond do
      current["status"] == status -> current
      tries == 0 -> flunk("run stayed #{current["status"]}")
      true -> Process.sleep(50) && await(app, run, status, tries - 1)
    end
  end

  # One journaled call; counts real executions with a message to the test.
  defp agent(test) do
    fn request, client, identity ->
      {:ok, begun} =
        W.journal_begin(
          client,
          Map.merge(identity, %{
            "key" => "call",
            "effect" => "read_only",
            "input" => request["envelope"]["input"]["workflow"]
          })
        )

      result =
        case begun do
          %{"state" => "completed", "result" => r} ->
            r

          _ ->
            send(test, :executed)
            r = %{"answer" => 42}

            {:ok, _} =
              W.journal_commit(
                client,
                Map.merge(identity, %{"key" => "call", "outcome" => "completed", "result" => r})
              )

            r
        end

      {:ok,
       %{
         "outcome" => "completed",
         "output" => result,
         "receipt_ref" => "fn-#{request["invocation"]}"
       }}
    end
  end

  test "a pushed attempt completes through the endpoint, which journals with its token" do
    app = server(function(agent(self())))
    run = submit(app, "p1")
    done = await(app, run, "completed")

    assert_received {:invoked, request, true}
    assert request["endpoint"] == "fn"
    assert request["envelope"]["operation"] == "push.agent"
    assert request["envelope"]["input"]["workflow"] == %{"q" => "p1"}
    assert request["deadline_unix_ms"] > System.system_time(:millisecond)
    assert_received :executed
    assert hd(done["steps"])["output"] == %{"answer" => 42}

    # The attempt records how the endpoint answered, and which dispatcher claimed it.
    remote = hd(hd(done["steps"])["attempts"])["remote_worker"]
    assert remote["worker_instance"] == "push:fn@#{node()}"

    assert %{
             "endpoint" => "fn",
             "invocations" => 1,
             "result" => "completed",
             "status" => 200,
             "error" => nil
           } =
             remote["push"]

    assert is_integer(remote["push"]["latency_ms"])

    # The endpoint appears in the worker inventory through presence.
    assert {:ok, %{"workers" => workers}} = W.inventory(app)

    assert %{"worker_id" => "push:fn", "max_concurrency" => 8, "freshness" => "fresh"} =
             Enum.find(workers, &(&1["worker_id"] == "push:fn"))

    assert %{"fn" => %{results: %{completed: 1}, in_flight: 0, timed: 1}} =
             Loom.Server.Push.stats(server_pid())

    text = Loom.Server.Push.prometheus(server_pid())
    assert text =~ ~s(loom_push_invocations_total{endpoint="fn",result="completed"} 1)
    assert text =~ ~s(loom_push_invocation_seconds_count{endpoint="fn"} 1)
  end

  test "the attempt token reaches only its own attempt's journal and completion" do
    test = self()

    probe = fn request, client, identity ->
      other = Map.put(identity, "attempt_id", "someone-else")

      send(
        test,
        {:probes,
         [
           W.discover(client, %{
             "operations" => [%{"operation" => "push.agent", "version" => "1"}]
           }),
           W.claim(client, identity),
           W.journal_begin(client, Map.merge(other, %{"key" => "k", "effect" => "read_only"})),
           Loom.Client.get(client, identity["workflow_id"]),
           W.status(client, identity)
         ]}
      )

      {:ok,
       %{"outcome" => "completed", "output" => %{}, "receipt_ref" => "r-#{request["invocation"]}"}}
    end

    app = server(function(probe))
    await(app, submit(app, "p2"), "completed")
    assert_received {:probes, [discover, claim, other, read, status]}

    for denied <- [discover, claim, other, read],
        do: assert({:error, %{status: 403}} = denied)

    assert {:ok, %{"state" => _}} = status

    forged = %{url: app.url, token: "loom-push.e30.AAAA"}

    assert {:error, %{status: 401}} =
             W.status(forged, %{"workflow_id" => "w", "attempt_id" => "a", "claim_id" => "c"})
  end

  test "an endpoint failure after the request is a lost worker; the next invocation reuses the journal" do
    test = self()
    inner = agent(test)

    crash_first = fn request, client, identity ->
      {:ok, _} = inner.(request, client, identity)

      if request["envelope"]["generation"] == 1,
        do: {:status, 500},
        else: inner.(request, client, identity)
    end

    app = server(function(crash_first))
    run = submit(app, "p3")
    done = await(app, run, "completed")

    assert_received :executed
    refute_received :executed
    attempts = Enum.sort_by(hd(done["steps"])["attempts"], & &1["number"])
    assert length(attempts) == 2
    assert hd(attempts)["retry"]["reason"] == "worker_lost"

    assert %{"result" => "lost", "status" => 500, "error" => "http_status_500"} =
             hd(attempts)["remote_worker"]["push"]
  end

  test "an unreachable endpoint is invoked again for the same attempt once it is up" do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)

    app = server(port)
    run = submit(app, "p4")
    Process.sleep(1_200)
    {:ok, current} = Loom.Client.get(app, run)
    assert current["status"] == "running"

    ^port = function(agent(self()), port)
    done = await(app, run, "completed")
    assert length(hd(done["steps"])["attempts"]) == 1
    assert_received {:invoked, %{"invocation" => n}, true} when n > 1
  end

  test "endpoints must use HTTPS off loopback and carry a secret" do
    base = %{
      name: "x",
      secret: @secret,
      context: context("push:x"),
      operations: [{"push.agent", "1"}]
    }

    assert [_] = Loom.Server.Push.endpoints!([Map.put(base, :url, "https://fn.example.com/loom")])

    assert [%{build_id: "v7"}] =
             Loom.Server.Push.endpoints!([
               Map.merge(base, %{url: "https://fn.example.com/loom", build_id: "v7"})
             ])

    for bad <- [
          Map.put(base, :url, "http://fn.example.com/loom"),
          Map.merge(base, %{url: "https://fn.example.com", secret: "short"}),
          Map.merge(base, %{url: "https://fn.example.com", labels: %{"gpu" => 1}}),
          Map.merge(base, %{url: "https://fn.example.com", build_id: ""})
        ] do
      assert (try do
                Loom.Server.Push.endpoints!([bad])
              rescue
                _ -> :rejected
              end) == :rejected
    end
  end

  test "private and reserved addresses are refused unless the endpoint allows them" do
    for ip <- [
          {127, 0, 0, 2},
          {10, 1, 2, 3},
          {172, 20, 0, 1},
          {192, 168, 1, 1},
          {169, 254, 169, 254},
          {100, 64, 0, 1},
          {0, 0, 0, 0, 0, 0, 0, 1},
          {0xFD00, 0, 0, 0, 0, 0, 0, 1},
          {0xFE80, 0, 0, 0, 0, 0, 0, 1},
          {0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 1}
        ],
        do: refute(Loom.Server.Push.Dispatcher.public?(ip), inspect(ip))

    for ip <- [{93, 184, 216, 34}, {8, 8, 8, 8}, {0x2606, 0x4700, 0, 0, 0, 0, 0, 1}],
        do: assert(Loom.Server.Push.Dispatcher.public?(ip), inspect(ip))

    port = function(agent(self()))
    # 127.0.0.2 is loopback but not named as such, so it is not implicitly allowed.
    app = server(port, url: "https://127.0.0.2:#{port}/loom")
    run = submit(app, "p5")
    Process.sleep(1_200)
    refute_received {:invoked, _, _}
    assert {:ok, %{"status" => "running"}} = Loom.Client.get(app, run)
  end

  test "TLS endpoints are pinned to the checked address and verified by host name" do
    san = {:Extension, {2, 5, 29, 17}, false, [{:dNSName, ~c"localhost"}]}

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: [key: @rsa],
          intermediates: [],
          peer: [key: @rsa, extensions: [san]]
        },
        client_chain: %{root: [key: @rsa], intermediates: [], peer: [key: @rsa]}
      })

    tls = [
      scheme: :https,
      thousand_island_options: [
        transport_options: [cert: server[:cert], key: server[:key], cacerts: server[:cacerts]]
      ]
    ]

    port = function(agent(self()), 0, tls)

    good =
      server(port,
        url: "https://localhost:#{port}/loom",
        allow_private: true,
        cacerts: client[:cacerts]
      )

    await(good, submit(good, "p6"), "completed")
    assert_received {:invoked, _, true}
  end

  test "a certificate for another name is never invoked" do
    san = {:Extension, {2, 5, 29, 17}, false, [{:dNSName, ~c"elsewhere.test"}]}

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: [key: @rsa],
          intermediates: [],
          peer: [key: @rsa, extensions: [san]]
        },
        client_chain: %{root: [key: @rsa], intermediates: [], peer: [key: @rsa]}
      })

    tls = [
      scheme: :https,
      thousand_island_options: [
        transport_options: [cert: server[:cert], key: server[:key], cacerts: server[:cacerts]]
      ]
    ]

    port = function(agent(self()), 0, tls)

    app =
      server(port,
        url: "https://localhost:#{port}/loom",
        allow_private: true,
        cacerts: client[:cacerts]
      )

    run = submit(app, "p7")
    Process.sleep(1_200)
    refute_received {:invoked, _, _}
    assert {:ok, %{"status" => "running"}} = Loom.Client.get(app, run)
  end

  test "throttling is a lost invocation unless the endpoint says it means not started" do
    test = self()
    inner = agent(test)

    throttle_first = fn request, client, identity ->
      if request["invocation"] == 1 and request["envelope"]["generation"] == 1,
        do: {:status, 429, [{"retry-after", "1"}]},
        else: inner.(request, client, identity)
    end

    app = server(function(throttle_first), throttle: :not_started)
    done = await(app, submit(app, "p8"), "completed")
    assert length(hd(done["steps"])["attempts"]) == 1
    assert_received {:invoked, %{"invocation" => 1}, true}
    assert_received {:invoked, %{"invocation" => 2}, true}
  end

  test "by default a throttled invocation is a lost worker" do
    test = self()
    inner = agent(test)

    throttle_first = fn request, client, identity ->
      if request["envelope"]["generation"] == 1,
        do: {:status, 503, []},
        else: inner.(request, client, identity)
    end

    app = server(function(throttle_first))
    done = await(app, submit(app, "p9"), "completed")
    attempts = Enum.sort_by(hd(done["steps"])["attempts"], & &1["number"])
    assert length(attempts) == 2
    assert hd(attempts)["retry"]["reason"] == "worker_lost"
  end

  test "a 202 response leaves completion to the function, with its token" do
    test = self()
    inner = agent(test)

    later = fn request, client, identity ->
      spawn(fn ->
        Process.sleep(300)
        {:ok, completion} = inner.(request, client, identity)
        send(test, {:completed_later, W.complete(client, Map.merge(identity, completion))})
      end)

      {:status, 202}
    end

    app = server(function(later))
    done = await(app, submit(app, "p10"), "completed")
    assert_received {:completed_later, {:ok, _}}
    assert length(hd(done["steps"])["attempts"]) == 1
    assert hd(done["steps"])["output"] == %{"answer" => 42}
  end

  test "an oversized response is a lost invocation" do
    test = self()
    inner = agent(test)

    huge_first = fn request, client, identity ->
      if request["envelope"]["generation"] == 1,
        do:
          {:raw,
           Jason.encode!(%{
             "outcome" => "completed",
             "output" => String.duplicate("x", 200_000),
             "receipt_ref" => "r"
           })},
        else: inner.(request, client, identity)
    end

    app = server(function(huge_first))
    done = await(app, submit(app, "p11"), "completed")
    attempts = Enum.sort_by(hd(done["steps"])["attempts"], & &1["number"])
    assert length(attempts) == 2
    assert hd(done["steps"])["output"] == %{"answer" => 42}
    assert hd(attempts)["remote_worker"]["push"]["error"] == "response_too_large"
  end

  test "an oversized error response is bounded too" do
    inner = agent(self())

    huge_error = fn request, client, identity ->
      if request["envelope"]["generation"] == 1,
        do: {:raw, 500, String.duplicate("e", 1_000_000)},
        else: inner.(request, client, identity)
    end

    app = server(function(huge_error))
    done = await(app, submit(app, "p12"), "completed")
    attempts = Enum.sort_by(hd(done["steps"])["attempts"], & &1["number"])
    assert hd(attempts)["remote_worker"]["push"]["error"] == "response_too_large"
  end
end
