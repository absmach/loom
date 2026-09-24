if System.get_env("LOOM_PG6_FIXTURE") == "1" do
  Code.require_file("pg6_database.exs", __DIR__)
  Code.require_file("pg6_trace.exs", __DIR__)
end

# Disposable host fixture launched by check_dashboard_load.py. Public SDK writes
# and reads; private VM/table observations are measurement only, never UI inputs.
defmodule Loom.Dashboard.LoadCheck do
  def run do
    root = System.fetch_env!("LOOM_LOAD_OUTPUT")
    count = System.fetch_env!("LOOM_LOAD_RUNS") |> String.to_integer()
    Application.put_env(:dashboard_host, :seed, false)
    Application.put_env(:dashboard_host, :capacity, %{max_workers: 4})
    Logger.configure(level: :warning)

    if System.get_env("LOOM_PG6_FIXTURE") == "1" do
      apply(Module.concat([PG6, Database]), :start_host, [])
    else
      {:ok, _} = Application.ensure_all_started(:dashboard_host)
    end

    table = :ets.new(:load_samples, [:public, :ordered_set])
    viewers = :ets.new(:load_viewers, [:public, :set])
    events = for event <- [:render, :handle_params], do: [:phoenix, :live_view, event, :stop]
    :ok = :telemetry.attach_many("loom-load", events, &__MODULE__.observe/4, {table, viewers})

    try do
      empty = memory(viewers)
      seed_started = now()
      seed(count, "studio")
      seed(div(count, 10), "review")
      watched = for n <- 1..2, do: watch(n)
      seeded = memory(viewers)

      manifest = %{
        runs: count,
        hidden_runs: div(count, 10),
        initial_total: count + 2,
        watched: watched,
        seed_ms: now() - seed_started,
        workers: 4
      }

      write(root, "ready.json", manifest)
      await_file(root, "start", 120_000)
      :ets.delete_all_objects(table)

      tracer =
        if System.get_env("LOOM_PG6_FIXTURE") == "1",
          do: apply(Module.concat([PG6, Trace]), :start, [table])

      before_load = memory(viewers)
      started = now()
      producer = Task.async(fn -> produce() end)
      readers = for _ <- 1..4, do: Task.async(fn -> reads(table, started + 20_000, count + 2) end)
      watcher = Task.async(fn -> finish_watched(watched) end)

      memory_samples =
        for _ <- 1..24 do
          sample = memory(viewers)
          Process.sleep(1000)
          sample
        end

      produced = Task.await(producer, 60_000)
      Enum.each(readers, &Task.await(&1, 60_000))
      Task.await(watcher, 60_000)

      {:ok, page} =
        Loom.list(DashboardHost.Loom, context(), include_usage: true, include_execution: true)

      expected = count + 82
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

      if tracer, do: apply(Module.concat([PG6, Trace]), :stop, [tracer])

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
      Application.stop(:dashboard_host)
      Application.stop(:mnesia)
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
    |> Task.async_stream(
      fn n ->
        {:ok, %{workflow_id: id}} = submit("Seed #{target} #{n}", 0, context(target))

        {:ok, _} =
          Loom.Testing.await_status(DashboardHost.Loom, context(target), id, :completed,
            timeout: 60_000,
            interval: 50
          )
      end,
      max_concurrency: 8,
      timeout: 90_000
    )
    |> Enum.each(fn {:ok, _} -> :ok end)
  end

  defp submit(title, delay, ctx) do
    fixture = Loom.Testing.fixture()
    definition = %{fixture | name: title, steps: [hd(fixture.steps)]}
    id = "load-#{System.unique_integer([:positive])}"

    command =
      Loom.Workflow.submission(definition, id, id, %{
        "title" => title,
        "mode" => "wait",
        "delay_ms" => delay
      })

    Loom.submit(DashboardHost.Loom, ctx, command)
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

    0..79
    |> Task.async_stream(
      fn n ->
        due = started + n * 250
        Process.sleep(max(0, due - now()))
        begin = now()
        {:ok, %{workflow_id: id}} = submit("Active #{n}", 750, context())
        admitted = now()

        {:ok, _} =
          Loom.Testing.await_status(DashboardHost.Loom, context(), id, :completed,
            timeout: 60_000,
            interval: 100
          )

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
            limit: 20,
            order: :created_desc,
            include_execution: true,
            include_usage: true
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
            bucket_ms: 3_600_001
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

    {tables, disk} =
      if :mnesia.system_info(:is_running) == :yes do
        tables =
          :mnesia.system_info(:tables)
          |> Enum.map(fn table ->
            %{
              name: to_string(table),
              rows: :mnesia.table_info(table, :size),
              bytes: :mnesia.table_info(table, :memory) * :erlang.system_info(:wordsize)
            }
          end)

        directory = Application.fetch_env!(:mnesia, :dir) |> List.to_string()

        disk =
          Path.wildcard(Path.join(directory, "**/*"))
          |> Enum.reduce(0, fn path, total ->
            case File.stat(path) do
              {:ok, %{type: :regular, size: size}} -> total + size
              _ -> total
            end
          end)

        {tables, disk}
      else
        {[], nil}
      end

    %{
      at_unix_ms: System.system_time(:millisecond),
      vm_bytes: :erlang.memory(:total),
      vm_processes: :erlang.system_info(:process_count),
      store_tables: tables,
      disk_bytes: disk,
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

Loom.Dashboard.LoadCheck.run()
