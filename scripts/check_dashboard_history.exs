# From packages/loom_dashboard: MIX_ENV=test mix run ../../scripts/check_dashboard_history.exs
# Disposable synthetic metadata. No provider calls or existing preview stores.
defmodule Loom.Dashboard.HistoryCheck do
  require Record
  import Phoenix.LiveViewTest

  Record.defrecordp(
    :project,
    Record.extract(:project, from: "../../apps/loom_store/include/loom_store.hrl")
  )

  def authorize(:read, _, %{workflow_id: "wf-" <> <<first, _::binary>>}, _)
      when first in [?0, ?1], do: :deny

  def authorize(_, _, _, _), do: :allow

  def run do
    root = Path.join(System.tmp_dir!(), "loom-d4-history-#{System.system_time(:nanosecond)}")
    File.mkdir!(root)
    Application.put_env(:mnesia, :dir, String.to_charlist(Path.join(root, "mnesia")))

    try do
      samples = for backend <- [:ets, :mnesia], sample <- measure(backend), do: sample
      IO.puts(Jason.encode!(%{result: "passed", iterations: 20, samples: samples}, pretty: true))
    after
      Application.stop(:mnesia)
      File.rm_rf!(root)
    end
  end

  defp measure(backend) do
    {:ok, instance} =
      Loom.start_link(
        id: "history-#{backend}",
        storage: backend,
        authorization: %{module: __MODULE__, options: %{}}
      )

    Process.unlink(instance)
    options = :loom_instance.options(instance)
    store = :loom_services.store(options)

    context = %{
      schema_version: 1,
      scope: %{application: "bench", tenant: "visible", resource: "runs"},
      actor: %{id: "operator", authority_ref: "fixture"}
    }

    definition = Loom.Testing.fixture()
    query = [from_unix_ms: 1000, before_unix_ms: 7000, bucket_ms: 250]

    try do
      {samples, _} =
        Enum.map_reduce([100, 1000, 5000], {0, 0, 0}, fn count, {previous, visible, unplaced} ->
          {added, missing} =
            Enum.reduce((previous + 1)..count, {0, 0}, fn n, {placed, unknown} ->
              c =
                put_in(context.scope.tenant, if(rem(n, 10) == 0, do: "foreign", else: "visible"))

              p =
                :loom_workflow.build(
                  options,
                  c,
                  Loom.Workflow.submission(definition, "run-#{n}", "run-#{n}", %{})
                )

              finish = if rem(n, 101) == 0, do: :null, else: 1000 + n
              # Every creation predates the selected finish interval.
              metadata =
                :loom_workflow.metadata(p) |> Map.merge(%{created_at: 1, finished_at: finish})

              :ok =
                :loom_store.put(
                  store,
                  :projects,
                  project(p, status: :completed, planning_context: %{workflow: metadata})
                )

              if c.scope.tenant == "visible" and
                   authorize(:read, c, %{workflow_id: project(p, :id)}, %{}) == :allow do
                if finish == :null, do: {placed, unknown + 1}, else: {placed + 1, unknown}
              else
                {placed, unknown}
              end
            end)

          expected = visible + added
          unknown = unplaced + missing
          {:ok, history} = Loom.history(instance, context, query)
          ^expected = history.summary.total
          ^unknown = history.unplaced_terminal_count
          24 = length(history.buckets)
          ^expected = Enum.sum(Enum.map(history.buckets, & &1.total))

          {:ok, %{total: 0}} =
            Loom.aggregate(instance, context,
              created_from_unix_ms: 1000,
              created_before_unix_ms: 7000
            )

          {:error, %{code: :query_limit_exceeded}} =
            Loom.history(instance, context, query ++ [scan_limit: 25])

          narrow = [from_unix_ms: 1000 + count - 49, before_unix_ms: 1001 + count, bucket_ms: 10]
          {:ok, narrow_history} = Loom.history(instance, context, narrow)
          true = narrow_history.summary.total <= 50
          ^unknown = narrow_history.unplaced_terminal_count
          html = render_component(&Loom.Dashboard.Components.finish_history/1, history: history)
          true = String.contains?(html, "finish-buckets")

          sample = %{
            backend: backend,
            stored_workflows: count,
            authorized_finishes: expected,
            unplaced: unknown,
            history: timing(fn -> Loom.history(instance, context, query) end),
            narrow_50_plus_unknown: timing(fn -> Loom.history(instance, context, narrow) end),
            bounded_refusal:
              timing(fn -> Loom.history(instance, context, query ++ [scan_limit: 25]) end),
            render_24_buckets:
              timing(fn ->
                render_component(&Loom.Dashboard.Components.finish_history/1, history: history)
              end),
            response_bytes: byte_size(Jason.encode!(history)),
            html_bytes: byte_size(html),
            store_memory_bytes: store_memory(store)
          }

          {sample, {count, expected, unknown}}
        end)

      samples
    after
      GenServer.stop(instance, :shutdown, 10_000)
    end
  end

  defp timing(fun) do
    fun.()

    samples =
      for _ <- 1..20 do
        :erlang.garbage_collect()
        {us, _} = :timer.tc(fun)
        us
      end
      |> Enum.sort()

    %{p50_us: Enum.at(samples, 9), p95_us: Enum.at(samples, 18), max_us: List.last(samples)}
  end

  defp store_memory({:loom_store_ets, tables}),
    do:
      Enum.reduce(tables, 0, fn {_, table}, n ->
        n + :ets.info(table, :memory) * :erlang.system_info(:wordsize)
      end)

  defp store_memory({:loom_store_mnesia, _}),
    do:
      Enum.reduce(:mnesia.system_info(:tables), 0, fn table, n ->
        n + :mnesia.table_info(table, :memory) * :erlang.system_info(:wordsize)
      end)
end

Loom.Dashboard.HistoryCheck.run()
