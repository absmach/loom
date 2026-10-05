# Retained acceptance artifact. Run from packages/loom_airlock with mix test PATH.
# Its own hash is recorded separately from the product source fingerprint.
Code.require_file(
  Path.expand("../../../../packages/loom_airlock/test/integration_test.exs", __DIR__)
)

defmodule Loom.Airlock.CrossApplicationQualification do
  use ExUnit.Case, async: false
  alias Loom.Airlock.IntegrationTest.{Provider, Policy, Never}
  alias Loom.Client.Worker.{Journal, Runtime}
  alias Loom.Client.Worker, as: W
  @gateway __MODULE__.Gateway
  defmodule UsagePolicy do
    def binding(id) do
      %{bindings: bindings} = :persistent_term.get(__MODULE__)

      Enum.find_value(bindings, {:error, :not_found}, fn {journal, client} ->
        case Loom.Airlock.Operation.binding(journal, client, id) do
          {:ok, _} = found -> found
          _ -> nil
        end
      end)
    end

    def admission(call) do
      with {:ok, binding} <- __MODULE__.binding(call.attempt_id) do
        {:ok, Map.merge(binding, %{max_tokens: 10, max_microunits: 10})}
      end
    end

    def settlement(report),
      do:
        {:ok,
         %{
           tokens: report.tokens,
           microunits: report.microunits,
           receipt_ref: "provider-" <> report.call_id
         }}

    def client(identity) do
      with {:ok, binding} <- __MODULE__.binding(identity["attempt_id"]), do: {:ok, binding.client}
    end
  end

  defmodule Handler do
    def prepare(envelope) do
      id = envelope["attempt_id"]
      call = %{attempt_id: id, call_id: "call-" <> id}

      :ok =
        Loom.Airlock.Gateway.prepare_call(
          Loom.Airlock.CrossApplicationQualification.Gateway,
          call
        )

      :ok =
        Loom.Airlock.Gateway.capture_call(
          Loom.Airlock.CrossApplicationQualification.Gateway,
          Map.merge(call, %{tokens: 3, microunits: 3, usage_status: :reported})
        )

      agent = :persistent_term.get({__MODULE__, :order})
      Agent.update(agent, &(&1 ++ [envelope["scope"]["application"]]))
      root = envelope["input"]["workflow"]["root"]

      {:ok,
       %{
         spec: %{workspace: Path.join(root, id)},
         argv: ["/bin/sh", "-c", "sleep 0.1; printf deterministic"]
       }}
    end

    def result(_, 0, _),
      do: %{"outcome" => "completed", "output" => %{}, "receipt_ref" => "verified-fixture"}
  end

  defp context(app, actor),
    do: %{
      schema_version: 1,
      scope: %{application: app, tenant: "account", resource: "runs"},
      actor: %{id: actor, authority_ref: actor}
    }

  defp eventually(f, n \\ 1500)
  defp eventually(_, 0), do: flunk("cross-application condition timed out")

  defp eventually(f, n) do
    case f.() do
      false ->
        Process.sleep(20)
        eventually(f, n - 1)

      value ->
        value
    end
  end

  @tag timeout: 90_000
  test "two applications retain weighted service, effects, sessions and usage across worker/service loss" do
    root = Path.join(System.tmp_dir!(), "loom-s4-cross-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    old = Application.get_env(:airlock, Airlock.Runner)
    Application.put_env(:airlock, Airlock.Runner, adapter: Provider, allow_host_execution: true)

    on_exit(fn ->
      if old,
        do: Application.put_env(:airlock, Airlock.Runner, old),
        else: Application.delete_env(:airlock, Airlock.Runner)

      :persistent_term.erase(UsagePolicy)
      :persistent_term.erase({Handler, :order})
      File.rm_rf!(root)
    end)

    pid = start_supervised!({Agent, fn -> %{} end}, id: :provider)
    Process.register(pid, Provider)
    order = start_supervised!({Agent, fn -> [] end}, id: :order)
    :persistent_term.put({Handler, :order}, order)
    start_supervised!(Airlock.Supervisor)
    table = :ets.new(:cross_policy, [:public])
    # Both execution cleanup acknowledgement and capture initially lose authority.
    :ets.insert(table, [{:runtime_stopped, true}, {:capture_usage, true}])
    fixture = Loom.Testing.fixture()

    fixture = %{
      fixture
      | name: "cross",
        steps: [%{hd(fixture.steps) | input: %{}}],
        limits: %{fixture.limits | max_cost_microunits: 1000, max_duration_ms: 120_000}
    }

    options = [
      id: "cross-#{System.unique_integer([:positive])}",
      name: __MODULE__.Instance,
      storage: Loom.Airlock.TestStorage.storage(),
      remote: %{max_outstanding: 64, recovery: :reattach, cancel_grace_ms: 8000},
      budget_microunits: 1000,
      authorization: %{module: Policy, options: %{table: table}},
      operations: %{
        {"fixture.draft", "1"} => %{
          module: Never,
          options: %{},
          effect: :billable,
          dispatch: :remote,
          pool: "shared",
          reserve_microunits: 20
        }
      }
    ]

    start_supervised!({Loom, options})

    server =
      start_supervised!(
        {Loom.Server,
         [
           instance: __MODULE__.Instance,
           workflows: %{{"cross", "1"} => fixture},
           http: [port: 0],
           authenticate: fn token ->
             [role, app] = String.split(token, ":")

             {:ok,
              %{
                context: context(app, token),
                workflows: [{"cross", "1"}],
                roles: [if(role == "app", do: :application, else: :worker)]
              }}
           end
         ]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"

    config = %{
      pool: "shared",
      command_id: "pause",
      expected_revision: 0,
      limit: 0,
      application_limit: 1,
      account_limit: 1,
      rate_limit: 1000,
      window_ms: 60_000,
      accounts: [
        %{application: "atomic-fixture", tenant: "account", weight: 1},
        %{application: "second-app", tenant: "account", weight: 3}
      ]
    }

    operator = context("atomic-fixture", "operator")
    {:ok, _} = Loom.Pools.configure(__MODULE__.Instance, operator, config)

    clients =
      Map.new(["atomic-fixture", "second-app"], &{&1, %{url: url, token: "worker:" <> &1}})

    journals =
      Map.new(Enum.with_index(clients), fn {{app, client}, i} ->
        journal =
          start_supervised!(
            {Journal,
             [
               journal: {:global, {__MODULE__, i}},
               name: "session-#{i}",
               client: client,
               directory: Path.join(root, "session-#{i}")
             ]},
            id: {:sessions, i}
          )

        {app, journal}
      end)

    journal_opts = [
      journal: __MODULE__.Outbox,
      name: :cross_gateway,
      client: clients["atomic-fixture"],
      directory: Path.join(root, "outbox")
    ]

    outbox = start_supervised!({Journal, journal_opts}, id: :outbox)

    :persistent_term.put(UsagePolicy, %{
      bindings: Enum.map(clients, fn {app, client} -> {journals[app], client} end)
    })

    start_supervised!(
      {Loom.Airlock.Gateway, [name: @gateway, journal: outbox, policy: UsagePolicy]}
    )

    runs =
      for app <- Map.keys(clients), n <- 1..12 do
        {:ok, %{"workflow_id" => id}} =
          Loom.Client.submit(%{url: url, token: "app:" <> app}, %{
            "command_id" => "run-#{n}",
            "host_run_id" => "run-#{n}",
            "workflow" => "cross",
            "version" => "1",
            "input" => %{"root" => root}
          })

        {app, id}
      end

    {_, foreign_run} = Enum.find(runs, fn {app, _} -> app == "atomic-fixture" end)

    assert {:error, %{status: 404}} =
             Loom.Client.get(%{url: url, token: "app:second-app"}, foreign_run)

    worker_opts =
      Map.new(Enum.with_index(clients), fn {{app, client}, i} ->
        opts = [
          name: if(i == 0, do: __MODULE__.A, else: __MODULE__.B),
          client: client,
          concurrency: 8,
          directory: Path.join(root, "worker-#{i}"),
          operations: %{
            {"fixture.draft", "1"} =>
              {Loom.Airlock.Operation,
               %{journal: journals[app], handler: Handler, evidence: Provider}}
          }
        ]

        start_supervised!({Runtime, opts})
        {app, opts}
      end)

    for {_, opts} <- worker_opts,
        do: eventually(fn -> Runtime.status(opts[:name]).active == 8 end)

    # Let every worker's authorized queued claim enter the fairness set.
    Process.sleep(600)

    {:ok, _} =
      Loom.Pools.configure(__MODULE__.Instance, operator, %{
        config
        | command_id: "serve",
          expected_revision: 1,
          limit: 1
      })

    b = worker_opts["second-app"]
    eventually(fn -> Runtime.status(b[:name]).blocked == 1 end)
    stop_supervised!(b[:name])
    stop_supervised!({Loom.Instance, options[:id]})
    start_supervised!({Loom, options})
    :ets.delete(table, :runtime_stopped)
    start_supervised!({Runtime, b})
    :ok = Runtime.retry_blocked(b[:name])

    for {app, id} <- runs do
      assert {:ok, _} =
               Loom.Testing.await_status(
                 __MODULE__.Instance,
                 context(app, "app:" <> app),
                 id,
                 :completed,
                 timeout: 30_000
               )
    end

    assert Enum.frequencies(Enum.take(Agent.get(order, & &1), 16)) == %{
             "atomic-fixture" => 4,
             "second-app" => 12
           }

    rows = Agent.get(Provider, &Map.values/1)
    assert length(rows) == 24
    assert Enum.all?(rows, &(&1.stopped and &1.executions == 1))
    assert length(Journal.records(outbox)) == 24
    stop_supervised!(Loom.Airlock.Gateway)
    stop_supervised!(:outbox)
    outbox = start_supervised!({Journal, journal_opts}, id: :outbox)

    start_supervised!(
      {Loom.Airlock.Gateway, [name: @gateway, journal: outbox, policy: UsagePolicy]}
    )

    :ets.delete(table, :capture_usage)
    assert %{delivered: 16} = Loom.Airlock.Gateway.drain(@gateway)
    assert %{delivered: 8} = Loom.Airlock.Gateway.drain(@gateway)
    assert %{delivered: 0} = Loom.Airlock.Gateway.drain(@gateway)

    charges =
      for {app, id} <- runs do
        {:ok, %{"steps" => [step]}} = Loom.Client.get(%{url: url, token: "app:" <> app}, id)
        [attempt] = step["attempts"]
        assert attempt["budget"]["usage_microunits"] == 3
        attempt["budget"]["usage_microunits"]
      end

    assert Enum.sum(charges) == 72

    {:ok, %{usage: %{held: 0, queued: 0}}} =
      Loom.Pools.get(__MODULE__.Instance, operator, %{pool: "shared"})
  end
end
