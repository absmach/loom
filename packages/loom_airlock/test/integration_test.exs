# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Airlock.IntegrationTest do
  use ExUnit.Case, async: false
  alias Loom.Client.Worker.{Journal, Runtime}
  alias Loom.Client.Worker, as: W

  # Independent runner lifetime: the worker can die while this provider survives.
  # It deliberately offers no isolation; commands are deterministic fixture inputs.
  defmodule Provider do
    alias Airlock.Runner.{Session, Host}

    def start_session(spec) do
      id = spec.session_id

      Agent.get_and_update(__MODULE__, fn state ->
        if Map.has_key?(state, id) do
          {{:error, :already_exists}, state}
        else
          File.mkdir_p!(spec.workspace)

          session = %Session{
            id: id,
            adapter: __MODULE__,
            workspace: spec.workspace,
            purpose: :generation
          }

          {{:ok, session},
           Map.put(state, id, %{session: session, stopped: false, executions: 0, handle: nil})}
        end
      end)
    end

    def stream(session, argv, opts \\ []) do
      {:ok, handle} = Host.stream(session, argv, opts)

      Agent.update(
        __MODULE__,
        &update_in(&1, [session.id], fn x ->
          %{x | executions: x.executions + 1, handle: handle}
        end)
      )

      {:ok, handle}
    end

    def stop_session(session) do
      row = Agent.get(__MODULE__, & &1[session.id])

      if row.handle do
        Host.signal(row.handle, :kill)
        Host.close(row.handle)
      end

      if stopped_process?(row.handle, 100) do
        Agent.update(__MODULE__, &put_in(&1, [session.id, :stopped], true))
        :ok
      else
        {:error, :cleanup_unknown}
      end
    end

    defp stopped_process?(nil, _), do: true
    defp stopped_process?(_, 0), do: false

    defp stopped_process?(handle, n) do
      case System.cmd("kill", ["-0", to_string(handle.os_pid)], stderr_to_stdout: true) do
        {_, code} when code != 0 ->
          true

        _ ->
          Process.sleep(10)
          stopped_process?(handle, n - 1)
      end
    end

    def attach(id) do
      case Agent.get(__MODULE__, & &1[id]) do
        %{stopped: false, session: session} -> {:ok, session}
        _ -> {:error, :not_found}
      end
    end

    def stopped(id) do
      if Agent.get(__MODULE__, &get_in(&1, [id, :stopped])),
        do: {:ok, "stop-" <> id},
        else: :unknown
    end

    def import_workspace(s, path, _opts),
      do: File.cp!(Path.join(path, "input"), Path.join(s.workspace, "input"))

    def export_workspace(s, path, _opts),
      do: File.cp!(Path.join(s.workspace, "output"), Path.join(path, "output"))

    def capabilities(_), do: Airlock.Runner.Host.capabilities(nil)
  end

  defmodule Handler do
    def prepare(envelope) do
      root = envelope["input"]["workflow"]["root"]

      argv =
        if envelope["input"]["workflow"]["coding"],
          do: ["/bin/sh", "-c", "cat input > output; printf built"],
          else: ["/bin/sh", "-c", "printf reviewed"]

      argv = if envelope["input"]["workflow"]["slow"], do: ["/bin/sleep", "30"], else: argv
      plan = %{spec: %{workspace: Path.join(root, "work")}, argv: argv}

      {:ok,
       if(envelope["input"]["workflow"]["coding"],
         do: Map.merge(plan, %{import: root, export: root}),
         else: plan
       )}
    end

    def result(_, 0, output),
      do: %{
        "outcome" => "completed",
        "output" => %{"text" => output},
        "receipt_ref" => "fixture-result"
      }

    def result(_, _, _),
      do: %{"outcome" => "failed", "output" => nil, "receipt_ref" => "fixture-failure"}
  end

  defmodule CallbackHandler do
    def prepare(envelope),
      do:
        {:ok,
         %{
           mode: :callback,
           cancel_timeout_ms: if(envelope["input"]["workflow"]["cooperative"], do: 2500, else: 0),
           spec: %{workspace: Path.join(envelope["input"]["workflow"]["root"], "callback")}
         }}

    def perform(envelope, session, control) do
      true = Runtime.allowed?(control)
      if envelope["input"]["workflow"]["raise"], do: raise("fixture callback failed")

      if envelope["input"]["workflow"]["cooperative"] do
        File.write!(Path.join(session.workspace, "entered"), "started")

        receive do
          {:loom_worker_cancel, _} -> Process.sleep(1200)
        end
      else
        if envelope["input"]["workflow"]["wait"], do: receive(do: (:finish -> :ok))
      end

      File.write!(Path.join(session.workspace, "evidence"), "retained")

      %{
        "outcome" => "completed",
        "output" => %{"checked" => true},
        "receipt_ref" => "callback-evidence",
        "usage_microunits" => if(envelope["input"]["workflow"]["cooperative"], do: 7, else: 0)
      }
    end
  end

  defmodule Policy do
    def authorize(action, _, evidence, %{table: t}) do
      cond do
        :ets.member(t, action) ->
          :deny

        action == :runtime_stopped ->
          case Provider.stopped(evidence.command.session_id) do
            {:ok, ref} when ref == evidence.command.receipt_ref -> :allow
            _ -> :deny
          end

        true ->
          :allow
      end
    end
  end

  defmodule Never do
    def execute(_, _), do: raise("remote only")
  end

  defmodule GatewayPolicy do
    def admission(call) do
      %{client: client, identity: identity} = :persistent_term.get(__MODULE__)

      if call[:request_body] in ["bounded request", ~s({"max_tokens":10})],
        do: {:ok, %{client: client, identity: identity, max_tokens: 10, max_microunits: 10}},
        else: {:error, :unbounded_request}
    end

    def settlement(%{usage_status: :unknown}), do: :unknown

    def settlement(report),
      do:
        {:ok,
         %{
           tokens: report[:tokens] || report.input_tokens + report.output_tokens,
           microunits: report[:microunits] || 7,
           receipt_ref: "provider-" <> report.call_id
         }}

    def binding(_), do: {:ok, :persistent_term.get(__MODULE__)}
    def client(_), do: {:ok, :persistent_term.get(__MODULE__).client}
  end

  defmodule ProjectionPolicy do
    def admission(call) do
      with {:ok, grant} <- GatewayPolicy.admission(call),
           do: {:ok, Map.put(grant, :request_body, "bounded forwarded request")}
    end

    defdelegate settlement(report), to: GatewayPolicy
    defdelegate client(identity), to: GatewayPolicy
    defdelegate binding(id), to: GatewayPolicy
    def settled(_, capture), do: notify(:settled, capture)
    def rejected(reservation), do: notify(:rejected, reservation)

    defp notify(kind, value) do
      {pid, table} = :persistent_term.get(__MODULE__)
      send(pid, {kind, value})
      if :ets.member(table, :projection_down), do: {:error, :unavailable}, else: :ok
    end
  end

  # Admission that also takes tokens from Loom's shared limiter.
  defmodule RatePolicy do
    def admission(call) do
      with {:ok, grant} <- GatewayPolicy.admission(call),
           do: {:ok, Map.put(grant, :rate_limits, [%{limiter: "tpm", units: 10, settle: :tokens}])}
    end

    defdelegate settlement(report), to: GatewayPolicy
    defdelegate client(identity), to: GatewayPolicy
    defdelegate binding(id), to: GatewayPolicy
  end

  defmodule ModelProvider do
    def init(opts), do: opts

    def call(conn, _) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      if body == ~s({"max_tokens":10}) do
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"usage":{"input_tokens":3,"output_tokens":4}}))
      else
        Plug.Conn.send_resp(conn, 400, "invalid fixture request")
      end
    end
  end

  defmodule GatewayHost do
    use Loom.Airlock.GatewayHost, server: Loom.Airlock.IntegrationTest.Gateway
  end

  setup do
    previous = Application.get_env(:airlock, Airlock.Runner)
    Application.put_env(:airlock, Airlock.Runner, adapter: Provider, allow_host_execution: true)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:airlock, Airlock.Runner, previous),
        else: Application.delete_env(:airlock, Airlock.Runner)
    end)

    start_supervised!({Agent, fn -> %{} end}, id: :provider)
    |> then(&Process.register(&1, Provider))

    start_supervised!(Airlock.Supervisor)
    table = :ets.new(:integration_policy, [:public])
    fixture = Loom.Testing.fixture()
    step = %{hd(fixture.steps) | input: %{}}

    fixture = %{
      fixture
      | name: "airlock",
        steps: [step],
        limits: %{fixture.limits | max_cost_microunits: 1000}
    }

    start_supervised!(
      {Loom,
       [
         id: "airlock-#{System.unique_integer([:positive])}",
         name: __MODULE__.Instance,
         storage: Loom.Airlock.TestStorage.storage(),
         remote: %{max_outstanding: 32, recovery: :reattach, cancel_grace_ms: 8000},
         budget_microunits: 1000,
         rate_limits: %{"tpm" => %{limit: 20, period_ms: 60_000}},
         authorization: %{module: Policy, options: %{table: table}},
         operations: %{
           {"fixture.draft", "1"} => %{
             module: Never,
             options: %{},
             effect: :idempotent_mutation,
             dispatch: :remote,
             reserve_microunits: 20
           }
         }
       ]}
    )

    server =
      start_supervised!(
        {Loom.Server,
         [
           instance: __MODULE__.Instance,
           workflows: %{{"airlock", "1"} => fixture},
           http: [port: 0],
           authenticate: fn token ->
             {:ok,
              %{
                context: context(token),
                workflows: [{"airlock", "1"}],
                roles: if(token == "app", do: [:application], else: [:worker])
              }}
           end
         ]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    client = %{url: "http://127.0.0.1:#{port}", token: "worker"}
    root = Path.join(System.tmp_dir!(), "loom-airlock-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    journal =
      start_supervised!(
        {Journal,
         [
           journal: __MODULE__.Journal,
           name: :airlock_fixture,
           client: client,
           directory: Path.join(root, "sessions")
         ]}
      )

    outbox =
      start_supervised!(
        {Journal,
         [
           journal: __MODULE__.Outbox,
           name: :gateway_fixture,
           client: client,
           directory: Path.join(root, "usage")
         ]},
        id: :outbox
      )

    gateway =
      start_supervised!(
        {Loom.Airlock.Gateway, [name: __MODULE__.Gateway, journal: outbox, policy: GatewayPolicy]}
      )

    %{
      client: client,
      root: root,
      fixture: fixture,
      journal: journal,
      outbox: outbox,
      gateway: gateway,
      table: table,
      opts: %{journal: journal, handler: Handler, evidence: Provider, client: client}
    }
  end

  test "deterministic session IDs reject traversal and retain exact identities" do
    id = "12345678-1234-1234-1234-123456789abc"
    assert Airlock.Runner.session_id(%{session_id: id}) == id
    assert {:error, :invalid_session_id} = Airlock.Runner.start_session(%{session_id: "../other"})
    assert_raise ArgumentError, fn -> Airlock.Runner.session_id(%{session_id: "../other"}) end
  end

  test "coding and non-coding workflows execute through the independent Airlock worker", c do
    File.write!(Path.join(c.root, "input"), "source")

    start_supervised!(
      {Runtime,
       [
         name: __MODULE__.Worker,
         client: c.client,
         directory: Path.join(c.root, "worker"),
         operations: %{{"fixture.draft", "1"} => {Loom.Airlock.Operation, c.opts}},
         concurrency: 1
       ]}
    )

    for coding <- [true, false] do
      id = submit(c, to_string(coding), %{"root" => c.root, "coding" => coding})

      assert {:ok, _} =
               Loom.Testing.await_status(__MODULE__.Instance, context("app"), id, :completed)
    end

    assert File.read!(Path.join(c.root, "output")) == "source"
    assert Enum.all?(Agent.get(Provider, &Map.values/1), &(&1.stopped and &1.executions == 1))
    assert Loom.Airlock.Maintenance.sweep(c.opts) == 2
    assert Journal.records(c.journal) == []
  end

  test "trusted host callbacks share durable sandbox cleanup and completion", c do
    opts = %{c.opts | handler: CallbackHandler}

    start_supervised!(
      {Runtime,
       [
         name: __MODULE__.Worker,
         client: c.client,
         directory: Path.join(c.root, "worker"),
         operations: %{{"fixture.draft", "1"} => {Loom.Airlock.Operation, opts}},
         concurrency: 1
       ]}
    )

    id = submit(c, "callback", %{"root" => c.root})

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), id, :completed)

    assert File.read!(Path.join([c.root, "callback", "evidence"])) == "retained"
    assert [%{stopped: true, executions: 0}] = Agent.get(Provider, &Map.values/1)
    assert Loom.Airlock.Maintenance.sweep(opts) == 1
    assert Journal.records(c.journal) == []
  end

  test "callback failure stops its session and retains an unresolved execution", c do
    opts = %{c.opts | handler: CallbackHandler}

    start_supervised!(
      {Runtime,
       [
         name: __MODULE__.Worker,
         client: c.client,
         directory: Path.join(c.root, "worker"),
         operations: %{{"fixture.draft", "1"} => {Loom.Airlock.Operation, opts}},
         concurrency: 1
       ]}
    )

    submit(c, "callback-error", %{"root" => c.root, "raise" => true})
    eventually(fn -> Runtime.status(__MODULE__.Worker).blocked == 1 end)
    assert [%{stopped: true}] = Agent.get(Provider, &Map.values/1)
    assert [%{"phase" => "finishing"}] = Journal.records(c.journal)

    assert %{"outcome" => "uncertain"} =
             Loom.Airlock.Operation.recover_entry(hd(Journal.records(c.journal)), opts)
  end

  test "callback cancellation stops its task and observes session cleanup", c do
    opts = %{c.opts | handler: CallbackHandler}

    start_supervised!(
      {Runtime,
       [
         name: __MODULE__.Worker,
         client: c.client,
         directory: Path.join(c.root, "worker"),
         operations: %{{"fixture.draft", "1"} => {Loom.Airlock.Operation, opts}},
         concurrency: 1
       ]}
    )

    id = submit(c, "callback-cancel", %{"root" => c.root, "wait" => true})
    eventually(fn -> Agent.get(Provider, &map_size/1) == 1 end)
    app = %{c.client | token: "app"}
    {:ok, run} = Loom.Client.get(app, id)

    assert {:ok, _} =
             Loom.Client.cancel(app, id, %{
               "command_id" => "callback-cancel",
               "expected_revision" => run["revision"],
               "reason" => "fixture cancellation"
             })

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), id, :cancelled,
               timeout: 10000
             )

    assert [%{stopped: true}] = Agent.get(Provider, &Map.values/1)
    refute File.exists?(Path.join([c.root, "callback", "evidence"]))
  end

  test "cooperative callback retains cleanup evidence beyond the old one-second cutoff", c do
    opts = %{c.opts | handler: CallbackHandler}

    start_supervised!(
      {Runtime,
       [
         name: __MODULE__.Worker,
         client: c.client,
         directory: Path.join(c.root, "worker"),
         cleanup_timeout_ms: 5000,
         operations: %{{"fixture.draft", "1"} => {Loom.Airlock.Operation, opts}},
         concurrency: 1
       ]}
    )

    id = submit(c, "callback-cooperative", %{"root" => c.root, "cooperative" => true})
    eventually(fn -> File.exists?(Path.join([c.root, "callback", "entered"])) end)
    app = %{c.client | token: "app"}
    {:ok, run} = Loom.Client.get(app, id)

    {:ok, _} =
      Loom.Client.cancel(app, id, %{
        "command_id" => "cancel-cooperative",
        "expected_revision" => run["revision"],
        "reason" => "stop and retain cleanup proof"
      })

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), id, :cancelled,
               timeout: 10000
             )

    {:ok, settled} = Loom.Client.get(app, id)
    [attempt] = hd(settled["steps"])["attempts"]
    assert attempt["budget"]["status"] == "settled"
    assert attempt["budget"]["usage_microunits"] == 7
    assert File.read!(Path.join([c.root, "callback", "evidence"])) == "retained"
    eventually(fn -> Runtime.status(__MODULE__.Worker).retained == 0 end)
    assert [%{stopped: true, executions: 0}] = Agent.get(Provider, &Map.values/1)
    assert Loom.Airlock.Maintenance.sweep(opts) == 1
    assert Journal.records(c.journal) == []
  end

  test "ambiguous creation is stopped from prepared state without re-execution", c do
    id = submit(c, "ambiguous-create", %{})
    identity = claim(c, id)
    session_id = "12345678-1234-1234-1234-123456789abc"
    assert {:ok, _} = W.runtime_prepare(c.client, Map.put(identity, "session_id", session_id))
    assert {:ok, _} = Provider.start_session(%{session_id: session_id, workspace: c.root})
    # The provider accepted creation but its reply never reached runtime_bound.
    entry = %{"identity" => identity, "session_id" => session_id, "phase" => "finishing"}
    assert :ok = Journal.put(c.journal, entry)
    assert %{"outcome" => "uncertain"} = Loom.Airlock.Operation.recover_entry(entry, c.opts)
    assert [%{stopped: true, executions: 0}] = Agent.get(Provider, &Map.values/1)

    assert {:ok, %{"runtime_session" => %{"state" => "stopped"}}} =
             W.runtime_status(c.client, identity)
  end

  test "an absent ambiguous creation remains unresolved until authoritative evidence", c do
    id = submit(c, "absent-create", %{})
    identity = claim(c, id)
    session_id = "12345678-1234-1234-1234-123456789abc"
    assert {:ok, _} = W.runtime_prepare(c.client, Map.put(identity, "session_id", session_id))
    entry = %{"identity" => identity, "session_id" => session_id, "phase" => "finishing"}
    assert :ok = Journal.put(c.journal, entry)
    assert :unknown = Loom.Airlock.Operation.recover_entry(entry, c.opts)

    assert {:ok, %{"runtime_session" => %{"state" => "prepared"}}} =
             W.runtime_status(c.client, identity)

    assert Agent.get(Provider, &map_size/1) == 0
  end

  test "gateway calls take shared rate limits, settle real tokens and are refused for now when short", c do
    id = submit(c, "limited", %{})
    cmd = claim(c, id)
    :persistent_term.put(GatewayPolicy, %{client: c.client, identity: cmd})
    on_exit(fn -> :persistent_term.erase(GatewayPolicy) end)
    stop_supervised!(Loom.Airlock.Gateway)

    gateway =
      start_supervised!(
        {Loom.Airlock.Gateway, [name: __MODULE__.Gateway, journal: c.outbox, policy: RatePolicy]}
      )

    call = %{call_id: "rl-1", attempt_id: cmd["attempt_id"], request_body: "bounded request"}
    assert :ok = Loom.Airlock.Gateway.prepare_call(gateway, call)

    # The call used 4 tokens of the 10 taken: 6 come back, 16 of 20 are left.
    report = Map.merge(call, %{usage_status: :reported, tokens: 4, microunits: 3})
    assert :ok = Loom.Airlock.Gateway.capture_call(gateway, report)
    assert :ok = Loom.Airlock.Gateway.prepare_call(gateway, %{call | call_id: "rl-2"})

    # This one used all 10: nothing comes back. (Settling keeps the attempt's budget free.)
    assert :ok =
             Loom.Airlock.Gateway.capture_call(gateway, %{report | call_id: "rl-2", tokens: 10})

    # 6 left, 10 needed: refused before forwarding, with when to retry (4 tokens at 20/min).
    assert {:error, %{status: 429, retry_after_ms: ms}} =
             Loom.Airlock.Gateway.prepare_call(gateway, %{call | call_id: "rl-3"})

    assert ms in 11_000..12_000
    assert {:error, %{status: 404}} = W.usage_status(c.client, Map.put(cmd, "call_id", "rl-3"))

    {:ok, %{limiters: [%{name: "tpm", buckets: [%{available: 6}]}]}} =
      Loom.rate_limits(__MODULE__.Instance, context("worker"))
  end

  test "gateway outbox retains lost capture replies and unknown liabilities", c do
    id = submit(c, "accounting", %{})
    cmd = claim(c, id)
    :persistent_term.put(GatewayPolicy, %{client: c.client, identity: cmd})
    on_exit(fn -> :persistent_term.erase(GatewayPolicy) end)
    call = %{call_id: "call-one", attempt_id: cmd["attempt_id"], request_body: "bounded request"}
    assert :ok = Loom.Airlock.Gateway.prepare_call(c.gateway, call)

    assert {:error, _} =
             Loom.Airlock.Gateway.prepare_call(c.gateway, %{
               call
               | call_id: "bad",
                 request_body: "unbounded"
             })

    :ets.insert(c.table, {:capture_usage, true})
    report = Map.merge(call, %{usage_status: :reported, tokens: 4, microunits: 3})
    assert :ok = Loom.Airlock.Gateway.capture_call(c.gateway, report)
    assert [%{"phase" => "capture"}] = Journal.records(c.outbox)
    assert %{delivered: 0} = Loom.Airlock.Gateway.drain(c.gateway)
    stop_supervised!(Loom.Airlock.Gateway)
    stop_supervised!(:outbox)

    outbox =
      start_supervised!(
        {Journal,
         [
           journal: __MODULE__.Outbox,
           name: :gateway_fixture,
           client: c.client,
           directory: Path.join(c.root, "usage")
         ]},
        id: :outbox
      )

    gateway =
      start_supervised!(
        {Loom.Airlock.Gateway, [name: __MODULE__.Gateway, journal: outbox, policy: GatewayPolicy]}
      )

    c = %{c | outbox: outbox, gateway: gateway}
    assert [%{"phase" => "capture"}] = Journal.records(c.outbox)
    :ets.delete(c.table, :capture_usage)
    assert %{delivered: 1} = Loom.Airlock.Gateway.drain(c.gateway)
    assert %{delivered: 0} = Loom.Airlock.Gateway.drain(c.gateway)

    assert {:ok, %{"settlement" => %{"microunits" => 3}}} =
             W.usage_status(c.client, Map.put(cmd, "call_id", "call-one"))

    unknown = %{call | call_id: "unknown"}
    assert :ok = Loom.Airlock.Gateway.prepare_call(c.gateway, unknown)

    assert :ok =
             Loom.Airlock.Gateway.capture_call(
               c.gateway,
               Map.put(unknown, :usage_status, :unknown)
             )

    assert {:ok, %{"status" => "reserved"}} =
             W.usage_status(c.client, Map.put(cmd, "call_id", "unknown"))
  end

  test "product projection survives gateway restart after Loom capture and retains no request body",
       c do
    id = submit(c, "projection", %{})
    cmd = claim(c, id)
    :persistent_term.put(GatewayPolicy, %{client: c.client, identity: cmd})
    :persistent_term.put(ProjectionPolicy, {self(), c.table})

    on_exit(fn ->
      :persistent_term.erase(GatewayPolicy)
      :persistent_term.erase(ProjectionPolicy)
    end)

    opts = [name: __MODULE__.ProjectionGateway, journal: c.outbox, policy: ProjectionPolicy]
    gateway = start_supervised!({Loom.Airlock.Gateway, opts}, id: :projection)

    call = %{
      call_id: "projection-call",
      attempt_id: cmd["attempt_id"],
      request_body: "bounded request"
    }

    assert {:ok, %{request_body: "bounded forwarded request"}} =
             Loom.Airlock.Gateway.prepare_call(gateway, call)

    refute Jason.encode!(Journal.records(c.outbox)) =~ "bounded"
    :ets.insert(c.table, {:projection_down, true})
    report = Map.merge(call, %{usage_status: :reported, tokens: 4, microunits: 3})
    assert :ok = Loom.Airlock.Gateway.capture_call(gateway, report)
    assert_receive {:settled, %{"microunits" => 3}}
    assert [%{"phase" => "capture"}] = Journal.records(c.outbox)

    assert {:ok, %{"status" => "settled"}} =
             W.usage_status(c.client, Map.put(cmd, "call_id", call.call_id))

    stop_supervised!(:projection)
    gateway = start_supervised!({Loom.Airlock.Gateway, opts}, id: :projection)
    :ets.delete(c.table, :projection_down)
    assert %{delivered: 1} = Loom.Airlock.Gateway.drain(gateway)
    assert_receive {:settled, %{"microunits" => 3}}
    assert Journal.records(c.outbox) == []
    assert %{delivered: 0} = Loom.Airlock.Gateway.drain(gateway)

    assert {:ok, %{"settlement" => %{"microunits" => 3}}} =
             W.usage_status(c.client, Map.put(cmd, "call_id", call.call_id))
  end

  test "definitive admission rejection retains a failed product acknowledgement", c do
    id = submit(c, "rejected-projection", %{})
    cmd = claim(c, id)
    :persistent_term.put(GatewayPolicy, %{client: c.client, identity: cmd})
    :persistent_term.put(ProjectionPolicy, {self(), c.table})

    on_exit(fn ->
      :persistent_term.erase(GatewayPolicy)
      :persistent_term.erase(ProjectionPolicy)
    end)

    gateway =
      start_supervised!({Loom.Airlock.Gateway, [journal: c.outbox, policy: ProjectionPolicy]},
        id: :projection
      )

    :ets.insert(c.table, [{:projection_down, true}, {:reserve_usage, true}])

    call = %{
      call_id: "denied-call",
      attempt_id: cmd["attempt_id"],
      request_body: "bounded request"
    }

    assert {:error, _} = Loom.Airlock.Gateway.prepare_call(gateway, call)
    assert_receive {:rejected, %{"call_id" => "denied-call"}}
    assert [%{"phase" => "rejected"}] = Journal.records(c.outbox)
    :ets.delete(c.table, :projection_down)
    assert %{delivered: 1} = Loom.Airlock.Gateway.drain(gateway)
    assert Journal.records(c.outbox) == []

    assert {:error, %{status: 404}} =
             W.usage_status(c.client, Map.put(cmd, "call_id", call.call_id))
  end

  test "real Airlock gateway reserves and captures the same provider call through HTTP", c do
    id = submit(c, "real-gateway", %{})
    cmd = claim(c, id)
    :persistent_term.put(GatewayPolicy, %{client: c.client, identity: cmd})
    upstream = start_supervised!({Bandit, plug: ModelProvider, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_, port}} = ThousandIsland.listener_info(upstream)
    old_gateway = Application.get_env(:airlock, Airlock.ModelGateway)
    old_token = Application.get_env(:airlock, Airlock.GatewayToken)

    Application.put_env(:airlock, Airlock.ModelGateway,
      host: GatewayHost,
      durable_host: GatewayHost,
      providers: %{"fixture" => %{base: "http://127.0.0.1:#{port}", credential: nil}}
    )

    Application.put_env(:airlock, Airlock.GatewayToken,
      attempt_authorizer: GatewayHost,
      require_fence: true,
      secret_key_base: String.duplicate("test-key", 16)
    )

    on_exit(fn ->
      for {key, old} <- [{Airlock.ModelGateway, old_gateway}, {Airlock.GatewayToken, old_token}] do
        if old,
          do: Application.put_env(:airlock, key, old),
          else: Application.delete_env(:airlock, key)
      end

      :persistent_term.erase(GatewayPolicy)
    end)

    token = Airlock.GatewayToken.sign(cmd["attempt_id"])
    :ets.insert(c.table, {:capture_usage, true})

    response =
      Plug.Test.conn(:post, "/fixture/v1/messages", ~s({"max_tokens":10}))
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
      |> Airlock.ModelGateway.call(Airlock.ModelGateway.init([]))

    assert response.status == 200
    assert [%{"capture" => capture, "reservation" => reservation}] = Journal.records(c.outbox)
    assert capture["call_id"] == reservation["call_id"]
    assert capture["tokens"] == 7
    :ets.delete(c.table, :capture_usage)
    assert %{delivered: 1} = Loom.Airlock.Gateway.drain(c.gateway)

    assert {:ok, %{"settlement" => %{"tokens" => 7}}} =
             W.usage_status(c.client, Map.put(cmd, "call_id", capture["call_id"]))

    :ets.insert(c.table, {:reserve_usage, true})

    refused =
      Plug.Test.conn(:post, "/fixture/v1/messages", ~s({"max_tokens":10}))
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
      |> Airlock.ModelGateway.call(Airlock.ModelGateway.init([]))

    assert refused.status == 503
    assert Journal.records(c.outbox) == []
  end

  test "worker restart recovers a retained result and never executes again", c do
    :ets.insert(c.table, {:runtime_stopped, true})

    worker = [
      name: __MODULE__.Worker,
      client: c.client,
      directory: Path.join(c.root, "worker"),
      operations: %{{"fixture.draft", "1"} => {Loom.Airlock.Operation, c.opts}},
      concurrency: 1
    ]

    start_supervised!({Runtime, worker})
    id = submit(c, "lost-cleanup-reply", %{"root" => c.root, "coding" => false})
    eventually(fn -> Runtime.status(__MODULE__.Worker).blocked == 1 end)
    assert [%{"phase" => "finishing"}] = Journal.records(c.journal)
    stop_supervised!(__MODULE__.Worker)
    :ets.delete(c.table, :runtime_stopped)
    start_supervised!({Runtime, worker})
    :ok = Runtime.retry_blocked(__MODULE__.Worker)

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), id, :completed)

    assert [row] = Agent.get(Provider, &Map.values/1)
    assert row.executions == 1 and row.stopped
  end

  test "cancellation observes session stop before publishing cancelled completion", c do
    start_supervised!(
      {Runtime,
       [
         name: __MODULE__.Worker,
         client: c.client,
         directory: Path.join(c.root, "worker"),
         operations: %{{"fixture.draft", "1"} => {Loom.Airlock.Operation, c.opts}},
         concurrency: 1
       ]}
    )

    id = submit(c, "cancel", %{"root" => c.root, "slow" => true})
    eventually(fn -> Enum.any?(Agent.get(Provider, &Map.values/1), &(&1.executions == 1)) end)
    app = %{c.client | token: "app"}
    {:ok, run} = Loom.Client.get(app, id)

    assert {:ok, _} =
             Loom.Client.cancel(app, id, %{
               "command_id" => "cancel",
               "expected_revision" => run["revision"],
               "reason" => "fixture cancellation"
             })

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), id, :cancelled,
               timeout: 10000
             )

    assert [row] = Agent.get(Provider, &Map.values/1)
    assert row.stopped and row.executions == 1
  end

  test "maintenance pages rotate past unresolved records", c do
    for n <- 1..20 do
      :ok = Journal.put(c.outbox, %{"identity" => %{"attempt_id" => "entry-#{n}"}})
    end

    first = Journal.page(c.outbox, 10)
    second = Journal.page(c.outbox, 10)
    assert MapSet.disjoint?(MapSet.new(first), MapSet.new(second))
    assert length(Enum.uniq(first ++ second)) == 20
    assert Journal.page(c.outbox, 10) == first
  end

  test "durable maintenance schedule coalesces downtime and forbids overlapping runs", c do
    command =
      Loom.Schedule.create(c.fixture, "recovery", "create-recovery", %{},
        interval_ms: 60_000,
        start_at_unix_ms: System.system_time(:millisecond) - 180_010,
        misfire: :coalesce,
        misfire_grace_ms: 1000,
        overlap: :forbid,
        enabled: true,
        reason: "recover retained sessions and usage"
      )

    assert {:ok, receipt} = Loom.create_schedule(__MODULE__.Instance, context("app"), command)
    assert {:ok, ^receipt} = Loom.create_schedule(__MODULE__.Instance, context("app"), command)

    occurrence =
      eventually(fn ->
        case Loom.schedule_history(__MODULE__.Instance, context("app"), "recovery") do
          {:ok, %{occurrences: [%{status: :accepted} = o]}} -> o
          _ -> false
        end
      end)

    assert occurrence.missed_count == 3
    {:ok, schedule} = Loom.schedule(__MODULE__.Instance, context("app"), "recovery")
    assert schedule.overlap == :forbid
    trigger = Loom.Schedule.trigger(schedule, "duplicate-during-run", "overlap fixture")

    assert {:error, %{code: :schedule_overlap}} =
             Loom.trigger_schedule(__MODULE__.Instance, context("app"), trigger)

    assert {:ok, _} =
             Loom.set_schedule(
               __MODULE__.Instance,
               context("app"),
               Loom.Schedule.change(schedule, "pause", false, "fixture finished")
             )

    opts = Map.put(c.opts, :gateway, c.gateway)

    start_supervised!(
      {Runtime,
       [
         name: __MODULE__.Worker,
         client: c.client,
         directory: Path.join(c.root, "worker"),
         operations: %{{"fixture.draft", "1"} => {Loom.Airlock.Maintenance, opts}},
         concurrency: 1
       ]}
    )

    assert {:ok, _} =
             Loom.Testing.await_status(
               __MODULE__.Instance,
               context("app"),
               occurrence.workflow_id,
               :completed
             )

    {:ok, schedule} = Loom.schedule(__MODULE__.Instance, context("app"), "recovery")

    assert {:ok, _} =
             Loom.trigger_schedule(
               __MODULE__.Instance,
               context("app"),
               Loom.Schedule.trigger(schedule, "after-settlement", "next maintenance")
             )
  end

  test "full adapter journal reclaims only acknowledged stopped receipts before provisioning",
       c do
    opts = %{c.opts | handler: CallbackHandler}

    start_supervised!(
      {Runtime,
       [
         name: __MODULE__.Worker,
         client: c.client,
         directory: Path.join(c.root, "worker"),
         concurrency: 1,
         operations: %{{"fixture.draft", "1"} => {Loom.Airlock.Operation, opts}}
       ]}
    )

    id = submit(c, "before-full", %{"root" => c.root})

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), id, :completed)

    for n <- 1..127 do
      :ok =
        Journal.put(c.journal, %{
          "identity" => %{"attempt_id" => "zz-unresolved-#{n}"},
          "phase" => "prepared"
        })
    end

    assert length(Journal.records(c.journal)) == 128
    id = submit(c, "after-full", %{"root" => c.root})

    assert {:ok, _} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), id, :completed)

    records = Journal.records(c.journal)
    assert length(records) == 128
    assert Enum.count(records, &(&1["phase"] == "prepared")) == 127
    assert map_size(Agent.get(Provider, & &1)) == 2
  end

  test "missing adapter intent settles as failed only after authority ends with no runtime prepared",
       c do
    id = submit(c, "never-prepared", %{})
    identity = claim(c, id)
    opts = Map.put(c.opts, :identity, identity)
    envelope = %{"attempt_id" => identity["attempt_id"]}
    assert :unknown = Loom.Airlock.Operation.recover(envelope, opts)
    {:ok, run} = Loom.Client.get(%{c.client | token: "app"}, id)

    {:ok, _} =
      Loom.Client.cancel(%{c.client | token: "app"}, id, %{
        "command_id" => "cancel-no-start",
        "expected_revision" => run["revision"],
        "reason" => "fixture"
      })

    eventually(fn ->
      match?({:ok, %{"allowed" => false}}, W.runtime_status(c.client, identity))
    end)

    assert %{"outcome" => "failed", "usage_microunits" => 0} =
             result =
             Loom.Airlock.Operation.recover(envelope, opts)

    assert {:ok, %{"recorded" => true}} = W.complete(c.client, Map.merge(identity, result))

    assert Agent.get(Provider, &map_size/1) == 0

    id2 = submit(c, "prepared-missing-intent", %{})
    identity2 = claim(c, id2)

    {:ok, _} =
      W.runtime_prepare(
        c.client,
        Map.put(identity2, "session_id", "12345678-1234-1234-1234-123456789abc")
      )

    assert :unknown =
             Loom.Airlock.Operation.recover(
               %{"attempt_id" => identity2["attempt_id"]},
               Map.put(c.opts, :identity, identity2)
             )
  end

  defp submit(c, key, input) do
    {:ok, %{"workflow_id" => id}} =
      Loom.Client.submit(%{c.client | token: "app"}, %{
        "command_id" => key,
        "workflow" => "airlock",
        "version" => "1",
        "host_run_id" => key,
        "input" => input
      })

    id
  end

  defp claim(c, id) do
    a =
      eventually(fn ->
        case W.pending(c.client, %{"workflow_id" => id}) do
          {:ok, %{"attempts" => [a]}} -> a
          _ -> false
        end
      end)

    cmd = %{"workflow_id" => id, "attempt_id" => a["attempt_id"], "claim_id" => "claim"}
    assert {:ok, _} = W.claim(c.client, cmd)
    assert {:ok, _} = W.start(c.client, cmd)
    cmd
  end

  defp context(actor),
    do: %{
      schema_version: 1,
      scope: %{application: "airlock", tenant: "a", resource: "runs"},
      actor: %{id: actor, authority_ref: actor}
    }

  defp eventually(f, n \\ 500)
  defp eventually(_, 0), do: flunk("timeout")

  defp eventually(f, n) do
    case f.() do
      false ->
        Process.sleep(10)
        eventually(f, n - 1)

      v ->
        v
    end
  end
end
