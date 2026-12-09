# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

Code.require_file("pg6_load_host.exs", __DIR__)
Code.require_file("pg6_trace.exs", __DIR__)
# Disposable host fixture launched by check_postgres_load.py. Public SDK writes
# and reads; private VM/table observations are measurement only, never UI inputs.
defmodule PG6.LoadCheck do
  def run do
    root = System.fetch_env!("LOOM_LOAD_OUTPUT")
    count = System.fetch_env!("LOOM_LOAD_RUNS") |> String.to_integer()
    Application.put_env(:dashboard_host, :seed, false)
    Application.put_env(:dashboard_host, :capacity, %{max_workers: 4})
    Logger.configure(level: :warning)
    PG6.LoadHost.start()
    table = :ets.new(:load_samples, [:public, :ordered_set])
    viewers = :ets.new(:load_viewers, [:public, :set])
    events = for event <- [:render, :handle_params], do: [:phoenix, :live_view, event, :stop]
    :ok = :telemetry.attach_many("loom-load", events, &__MODULE__.observe/4, {table, viewers})

    try do
      empty = memory(viewers)
      seed_started = now()
      seed(count, "studio")
      seed(div(count, 10), "review")
      PG6.LoadHost.stop()
      PG6.LoadHost.start()
      watched = for n <- 1..2, do: watch(n)
      seeded = memory(viewers)

      manifest = %{
        runs: count,
        hidden_runs: div(count, 10),
        initial_total: count + 2,
        watched: watched,
        seed_ms: now() - seed_started,
        workers: 4,
        seconds: seconds(),
        input_bytes: 2048,
        output_bytes: 2048
      }

      write(root, "ready.json", manifest)
      await_file(root, "start", 120_000)
      :ets.delete_all_objects(table)
      tracer = PG6.Trace.start(table)
      before_load = memory(viewers)
      started = now()
      producer = Task.async(fn -> produce() end)

      readers =
        for _ <- 1..4,
            do: Task.async(fn -> reads(table, started + seconds() * 1000, count + 2) end)

      watcher = Task.async(fn -> finish_watched(watched) end)

      memory_samples =
        for n <- 1..(seconds() + 4) do
          sample = memory(viewers)
          if rem(n, 30) == 0, do: write(root, "progress.json", %{second: n, memory: sample})
          Process.sleep(1000)
          sample
        end

      produced = Task.await(producer, 120_000)
      Enum.each(readers, &Task.await(&1, 60_000))
      Task.await(watcher, 60_000)

      {:ok, page} =
        Loom.list(DashboardHost.Loom, context(),
          include_usage: true,
          scan_limit: 200_000,
          attempt_scan_limit: 200_000,
          execution_scan_limit: 200_000,
          include_execution: true
        )

      expected = count + 2 + seconds() * 4
      ^expected = page.aggregate.total
      ^expected = page.aggregate.by_status.completed
      0 = page.aggregate.usage.total_usage_microunits
      :available = page.aggregate.execution.status
      {:ok, hidden} = Loom.list(DashboardHost.Loom, context("review"))
      true = hidden.aggregate.total == div(count, 10)
      active_done = memory(viewers)
      write(root, "work-done.json", %{total: expected, produced: length(produced)})
      await_file(root, "closed", 90_000)
      await_closed(viewers, now() + 10_000)
      Process.sleep(2000)
      settled = memory(viewers)

      telemetry =
        case Loom.telemetry(DashboardHost.Loom, context()) do
          {:ok, data} -> data
        end

      PG6.Trace.stop(tracer)

      durations =
        :ets.tab2list(table)
        |> Enum.group_by(fn {{kind, _}, _} -> kind end, fn {_, value} -> value end)

      samples = Map.new(durations, fn {kind, values} -> {kind, summary(values)} end)

      report = %{
        result: "passed",
        fixture: manifest,
        elapsed_ms: now() - started,
        produced: length(produced),
        producer: summary(Enum.map(produced, & &1.completion_ms)),
        submission: summary(Enum.map(produced, & &1.submit_ms)),
        offered_lag: summary(Enum.map(produced, & &1.offered_lag_ms)),
        measurements_ms: samples,
        memory: %{
          empty: empty,
          seeded: seeded,
          before_load: before_load,
          active_done: active_done,
          settled: settled,
          samples: memory_samples
        },
        telemetry: telemetry,
        final_total: expected,
        viewer_processes_seen: :ets.info(viewers, :size)
      }

      write(root, "server.json", report)
    after
      :telemetry.detach("loom-load")
      PG6.LoadHost.stop()
    end
  end

  def observe(
        [:phoenix, :live_view, kind, :stop],
        measurements,
        %{socket: %{view: Loom.Dashboard.Live} = socket},
        {table, viewers}
      ) do
    if Phoenix.LiveView.connected?(socket) do
      :ets.insert(viewers, {self()})

      record(
        table,
        kind,
        System.convert_time_unit(measurements.duration, :native, :microsecond) / 1000
      )
    end
  end

  def observe(_, _, _, _), do: :ok

  defp context(target \\ "studio") do
    {:ok, access} = DashboardHost.Access.resolve_target(%{"demo_user" => "operator"}, target)
    access.context
  end

  defp seed(count, target) do
    1..count
    |> Enum.chunk_every(2_000)
    |> Enum.each(fn batch ->
      seed_batch(batch, count, target)
      # Seeding is outside measurement. Reopen through the host lifecycle between
      # batches so 100k normal SDK runs do not retain 100k idle process trees.
      PG6.LoadHost.stop()
      PG6.LoadHost.start()
    end)
  end

  defp seed_batch(batch, count, target) do
    batch
    |> Task.async_stream(
      fn n ->
        {:ok, %{workflow_id: id}} = submit("Seed #{target} #{n}", 0, context(target))

        {:ok, run} =
          Loom.Testing.await_status(DashboardHost.Loom, context(target), id, :completed,
            timeout: 60_000,
            interval: 50
          )

        report_model(run, context(target))
        n
      end,
      max_concurrency: 8,
      timeout: 90_000
    )
    |> Enum.each(fn {:ok, n} ->
      if rem(n, 100) == 0, do: IO.puts("SEED #{target} #{n}/#{count}")
    end)
  end

  defp submit(title, delay, ctx) do
    fixture = Loom.Testing.fixture()
    definition = %{fixture | name: title, steps: [hd(fixture.steps)]}
    id = "load-#{System.unique_integer([:positive])}"

    input = %{"title" => title, "mode" => "wait", "delay_ms" => delay, "padding" => ""}

    input =
      Map.put(input, "padding", String.duplicate("i", 2048 - byte_size(Jason.encode!(input))))

    2048 = byte_size(Jason.encode!(input))
    command = Loom.Workflow.submission(definition, id, id, input)

    Loom.submit(DashboardHost.Loom, ctx, command)
  end

  defp report_model(run, ctx) do
    step = hd(run.steps)
    attempt = hd(step.attempts)

    {:ok, _} =
      Loom.report_attempt(DashboardHost.Loom, ctx, %{
        schema_version: 1,
        workflow_id: run.workflow_id,
        step_id: step.id,
        attempt_id: attempt.attempt_id,
        command_id: "pg6-model",
        expected_revision: 0,
        reason: "Deterministic local fixture identity",
        attribution: %{
          status: :reported,
          identities: [%{kind: "model", name: "pg6-local", source: "fixture"}]
        }
      })
  end

  defp watch(n) do
    {:ok, %{workflow_id: id}} = DashboardHost.Demo.submit("Watched #{n}")
    {:ok, _} = Loom.Testing.await_status(DashboardHost.Loom, context(), id, :waiting_for_approval)
    id
  end

  defp finish_watched(ids) do
    Process.sleep(5000)

    for id <- ids do
      {:ok, run} = Loom.get(DashboardHost.Loom, context(), id)

      {:ok, command} =
        Loom.Workflow.decision(run, "accept", "load-approve-#{id}", :approve, "fixture")

      command = %{command | receipt_ref: DashboardHost.Policy.receipt(context(), command)}
      {:ok, _} = Loom.decide_gate(DashboardHost.Loom, context(), command)
    end
  end

  defp produce do
    started = now()

    0..(seconds() * 4 - 1)
    |> Task.async_stream(
      fn n ->
        due = started + n * 250
        Process.sleep(max(0, due - now()))
        begin = now()
        {:ok, %{workflow_id: id}} = submit("Active #{n}", 750, context())
        admitted = now()

        {:ok, run} =
          Loom.Testing.await_status(DashboardHost.Loom, context(), id, :completed,
            timeout: 60_000,
            interval: 100
          )

        report_model(run, context())

        %{submit_ms: admitted - begin, completion_ms: now() - begin, offered_lag_ms: begin - due}
      end,
      max_concurrency: 8,
      timeout: 90_000
    )
    |> Enum.map(fn {:ok, value} -> value end)
  end

  defp reads(table, deadline, minimum) do
    if now() < deadline do
      query(table, :list, fn ->
        {:ok, page} =
          Loom.list(DashboardHost.Loom, context(),
            limit: 50,
            order: :created_desc,
            include_execution: true,
            include_usage: true,
            scan_limit: 200_000,
            attempt_scan_limit: 200_000,
            execution_scan_limit: 200_000
          )

        true = page.aggregate.total >= minimum
        :available = page.aggregate.execution.status
        :available = page.aggregate.usage.status
        true = Enum.all?(page.workflows, &(!String.starts_with?(&1.name, "Seed review")))
      end)

      query(table, :history, fn ->
        time = System.system_time(:millisecond)

        {:ok, _} =
          Loom.history(DashboardHost.Loom, context(),
            from_unix_ms: time - 86_400_000,
            before_unix_ms: time + 1,
            bucket_ms: 3_600_001,
            scan_limit: 200_000
          )
      end)

      Process.sleep(1000)
      reads(table, deadline, minimum)
    end
  end

  defp query(table, key, fun) do
    {us, _} = :timer.tc(fun)
    record(table, key, us / 1000)
  end

  defp record(table, kind, ms),
    do: :ets.insert(table, {{kind, System.unique_integer([:positive])}, ms})

  defp seconds, do: System.fetch_env!("LOOM_LOAD_SECONDS") |> String.to_integer()

  defp now, do: System.monotonic_time(:millisecond)

  defp memory(viewers) do
    states =
      :ets.tab2list(viewers)
      |> Enum.flat_map(fn {pid} ->
        case Process.info(pid, [:memory, :message_queue_len]) do
          nil -> []
          state -> [Map.new(state)]
        end
      end)

    %{
      at_unix_ms: System.system_time(:millisecond),
      vm_bytes: :erlang.memory(:total),
      vm_processes: :erlang.system_info(:process_count),
      live_viewers: length(states),
      viewer_bytes: Enum.sum(Enum.map(states, & &1.memory)),
      largest_viewer_bytes: Enum.max(Enum.map(states, & &1.memory), fn -> 0 end),
      max_viewer_queue: Enum.max(Enum.map(states, & &1.message_queue_len), fn -> 0 end)
    }
  end

  defp await_closed(viewers, deadline) do
    if Enum.any?(:ets.tab2list(viewers), fn {pid} -> Process.alive?(pid) end) do
      true = now() < deadline
      Process.sleep(100)
      await_closed(viewers, deadline)
    end
  end

  defp await_file(root, name, timeout), do: wait(root, name, now() + timeout)

  defp wait(root, name, deadline) do
    unless File.exists?(Path.join(root, name)) do
      true = now() < deadline
      Process.sleep(100)
      wait(root, name, deadline)
    end
  end

  defp write(root, name, value) do
    path = Path.join(root, name)
    File.write!(path <> ".tmp", Jason.encode!(value, pretty: true))
    File.rename!(path <> ".tmp", path)
  end

  defp summary(values) do
    sorted = Enum.sort(values)
    count = length(sorted)

    %{
      count: count,
      p50: Enum.at(sorted, max(0, ceil(count * 0.50) - 1)),
      p95: Enum.at(sorted, max(0, ceil(count * 0.95) - 1)),
      p99: Enum.at(sorted, max(0, ceil(count * 0.99) - 1)),
      max: List.last(sorted)
    }
  end
end

PG6.LoadCheck.run()
