# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Thresholds declared in docs/archive/design/s6-service-release.md before measurement.
defmodule S6Load do
  alias Loom.Client.{Lifecycle, Worker}
  def authorize(_, _, _, _), do: :allow
  def execute(_, _), do: raise("remote only")

  def request(t, f) do
    start = System.monotonic_time(:microsecond)
    result = f.()

    :ets.insert(
      t,
      {{:latency, System.unique_integer([:positive])},
       System.monotonic_time(:microsecond) - start}
    )

    result
  end

  def await(t, f, predicate, left \\ 1000)
  def await(_, _, _, 0), do: raise("workflow progress timed out")

  def await(t, f, predicate, left) do
    {:ok, value} = request(t, f)

    if predicate.(value),
      do: value,
      else:
        (
          Process.sleep(10)
          await(t, f, predicate, left - 1)
        )
  end

  def run(client, other, lane, n, t) do
    worker = %{client | token: client.token <> "-worker"}
    id = "lane-#{lane}-#{n}"
    command = %{command_id: id, host_run_id: id, workflow: "soak", version: "1", input: %{}}

    {:ok, %{"workflow_id" => w} = receipt} =
      request(t, fn -> Loom.Client.submit(client, command) end)

    {:ok, ^receipt} = request(t, fn -> Loom.Client.submit(client, command) end)
    {:error, %{status: 404}} = request(t, fn -> Loom.Client.get(other, w) end)

    %{"attempts" => [attempt]} =
      await(t, fn -> Worker.pending(worker, %{workflow_id: w}) end, &(&1["attempts"] != []))

    identity = %{workflow_id: w, attempt_id: attempt["attempt_id"], claim_id: id}
    {:ok, _} = request(t, fn -> Worker.claim(worker, identity) end)
    {:ok, _} = request(t, fn -> Worker.start(worker, identity) end)

    {:ok, _} =
      request(t, fn ->
        Worker.reserve_usage(
          worker,
          Map.merge(identity, %{call_id: id, max_tokens: 2, max_microunits: 2})
        )
      end)

    true = :ets.insert_new(t, {{:effect, lane, n}, 1})
    capture = Map.merge(identity, %{call_id: id, microunits: 1, tokens: 1, receipt_ref: id})
    {:ok, charge} = request(t, fn -> Worker.capture_usage(worker, capture) end)
    {:ok, ^charge} = request(t, fn -> Worker.capture_usage(worker, capture) end)

    complete =
      Map.merge(identity, %{outcome: "completed", output: %{"done" => true}, receipt_ref: id})

    {:ok, completion} = request(t, fn -> Worker.complete(worker, complete) end)
    {:ok, ^completion} = request(t, fn -> Worker.complete(worker, complete) end)
    await(t, fn -> Loom.Client.get(client, w) end, &(&1["status"] == "completed"))
  end

  def lane(client, other, lane, n, deadline, t) do
    if n <= 32 or System.monotonic_time(:millisecond) < deadline do
      run(client, other, lane, n, t)
      lane(client, other, lane, n + 1, deadline, t)
    else
      n - 1
    end
  end

  def history(client, app) do
    {:ok, _} =
      Lifecycle.import_open(client, %{
        command_id: "history",
        batch_id: "history",
        source: "soak",
        unit_version: "microunits-v1",
        expected_rows: 512
      })

    for chunk <- 0..7 do
      rows =
        for n <- 1..64,
            do: %{
              call_id: "history-#{app}-#{chunk * 64 + n}",
              tokens: 1,
              microunits: 1,
              receipt_ref: "provider"
            }

      {:ok, _} =
        Lifecycle.import_chunk(client, %{
          command_id: "chunk-#{chunk}",
          chunk_id: "#{chunk}",
          batch_id: "history",
          rows: rows
        })
    end

    {:ok, %{"complete" => true, "digest" => digest}} =
      Lifecycle.import_preview(client, %{batch_id: "history"})

    {:ok, _} =
      Lifecycle.import_activate(client, %{
        command_id: "activate",
        batch_id: "history",
        digest: digest
      })
  end
end

[directory] = System.argv()

config = %{
  host: "127.0.0.1",
  port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
  database: "loom_pg_server",
  username: "loom_runtime",
  password: System.fetch_env!("LOOM_PG_TEST_RUNTIME_PASSWORD"),
  tls: :local
}

{:ok, pool} = Loom.Postgres.start_pool(:s6_load, config)

{:ok, authority} =
  Loom.Postgres.start_pool(:s6_load_authority, %{config | database: "loom_s5_authority"})

recovery = %{module: :loom_recovery_pg, options: %{pool: authority}}
{:ok, _} = Loom.RecoveryAuthority.initialize("s6-load", 10000, recovery.options)
d = Loom.Testing.fixture()

d = %{
  d
  | name: "soak",
    steps: [hd(d.steps)],
    limits: %{d.limits | max_cost_microunits: 100, max_duration_ms: 300_000}
}

{:ok, instance} =
  Loom.start_link(
    id: "s6-load",
    storage: {:postgres, pool},
    recovery: recovery,
    budget_microunits: 100_000,
    authorization: %{module: S6Load, options: %{}},
    operations: %{
      {"fixture.draft", "1"} => %{
        module: S6Load,
        options: %{},
        effect: :billable,
        dispatch: :remote,
        reserve_microunits: 2
      }
    }
  )

principals =
  Map.new(["a", "b"], fn app ->
    {app,
     %{
       context: %{
         schema_version: 1,
         scope: %{application: "soak-" <> app, tenant: "account", resource: "runs"},
         actor: %{id: app, authority_ref: app}
       },
       roles: [:application, :operator, :accounting],
       workflows: [{"soak", "1"}]
     }}
  end)

principals =
  Enum.reduce(principals, principals, fn {app, principal}, acc ->
    Map.put(acc, app <> "-worker", %{principal | roles: [:worker]})
  end)

{module, function, args} =
  Loom.Server.child_spec(
    instance: instance,
    workflows: %{{"soak", "1"} => d},
    http: [port: 0],
    authenticate: fn token -> Map.fetch(principals, token) end
  ).start

{:ok, server} = apply(module, function, args)
{:ok, {_, port}} = ThousandIsland.listener_info(server)
clients = Map.new(["a", "b"], &{&1, %{url: "http://127.0.0.1:#{port}", token: &1}})

for {app, client} <- clients do
  {:ok, _} =
    Loom.Client.Lifecycle.policy_set(client, %{
      command_id: "policy",
      expected_revision: 0,
      min_age_ms: 0,
      max_workflows: 10000,
      max_hot_workflows: 10000,
      max_history_rows: 10000,
      max_lifecycle_rows: 50000
    })

  S6Load.history(client, app)
end

t = :ets.new(:measurements, [:public])
# Warm code and pools before recording idle retained-memory baseline.
S6Load.run(clients["a"], clients["b"], 0, 0, t)
:ets.delete_all_objects(t)
for pid <- Process.list(), do: :erlang.garbage_collect(pid)
baseline = :erlang.memory(:total)
started = System.monotonic_time(:millisecond)

counts =
  1..8
  |> Task.async_stream(
    fn lane ->
      app = if rem(lane, 2) == 0, do: "a", else: "b"
      other = if app == "a", do: "b", else: "a"
      {app, S6Load.lane(clients[app], clients[other], lane, 1, started + 60000, t)}
    end, max_concurrency: 8, timeout: 180_000)
  |> Enum.map(fn {:ok, value} -> value end)

elapsed = System.monotonic_time(:millisecond) - started
runs = Enum.sum(Enum.map(counts, &elem(&1, 1)))

latencies =
  :ets.tab2list(t)
  |> Enum.flat_map(fn
    {{:latency, _}, us} -> [us / 1000]
    _ -> []
  end)
  |> Enum.sort()

p95 = Enum.at(latencies, ceil(length(latencies) * 0.95) - 1)
^runs = :ets.select_count(t, [{{{:effect, :_, :_}, 1}, [], [true]}])

for {app, client} <- clients do
  expected = 512 + Enum.sum(for {^app, n} <- counts, do: n) + if(app == "a", do: 1, else: 0)

  {:ok, %{"usage" => %{"total_microunits" => ^expected, "held_attempts" => 0}}} =
    Loom.Client.Lifecycle.status(client, %{})
end

:ets.delete(t)
for pid <- Process.list(), do: :erlang.garbage_collect(pid)
retained = :erlang.memory(:total) - baseline
rate = runs / (elapsed / 1000)

metrics = %{
  runs: runs,
  applications: 2,
  submitters: 8,
  historical_calls: 1024,
  seconds: elapsed / 1000,
  request_p95_ms: p95,
  requests: length(latencies),
  runs_per_second: rate,
  retained_memory_growth_bytes: retained,
  duplicate_effects: 0,
  duplicate_charges: 0,
  cross_scope_reads: 0,
  schedulers: :erlang.system_info(:schedulers_online),
  otp: to_string(:erlang.system_info(:otp_release)),
  machine: to_string(:erlang.system_info(:system_architecture)),
  thresholds: %{
    minimum_runs: 256,
    minimum_seconds: 60,
    maximum_p95_ms: 2000,
    minimum_runs_per_second: 2,
    maximum_retained_memory_growth_bytes: 134_217_728
  }
}

passed = runs >= 256 and elapsed >= 60000 and p95 < 2000 and rate >= 2 and retained < 134_217_728

File.write!(
  Path.join(directory, "load-result.json"),
  Jason.encode!(Map.put(metrics, :result, if(passed, do: "passed", else: "failed")))
)

true = passed
IO.puts("S6 load and soak: passed")
System.halt(0)
