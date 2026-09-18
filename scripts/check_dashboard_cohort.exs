# From packages/loom_dashboard:
# MIX_ENV=test mix run ../../scripts/check_dashboard_cohort.exs
# Synthetic stored metadata only: no operations, provider calls or preview hosts.
defmodule Loom.Dashboard.CohortCheck do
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
    root =
      Path.join(
        System.tmp_dir!(),
        "loom-d4-cohort-#{System.system_time(:nanosecond)}-#{System.unique_integer([:positive])}"
      )

    File.mkdir!(root)
    Application.put_env(:mnesia, :dir, String.to_charlist(Path.join(root, "mnesia")))

    try do
      results = for backend <- [:ets, :mnesia], do: measure(backend, root)

      IO.puts(
        Jason.encode!(%{result: "passed", iterations: 20, samples: List.flatten(results)},
          pretty: true
        )
      )
    after
      Application.stop(:mnesia)
      File.rm_rf!(root)
    end
  end

  defp measure(backend, root) do
    {:ok, instance} =
      Loom.start_link(
        id: "cohort-#{backend}",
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
    query = [created_from_unix_ms: 1000, created_before_unix_ms: 100_000]

    try do
      {samples, _} =
        Enum.map_reduce([100, 1000, 5000], {0, 0}, fn count, {previous, visible} ->
          added =
            Enum.count((previous + 1)..count, fn n ->
              tenant = if rem(n, 10) == 0, do: "other", else: "visible"
              c = put_in(context.scope.tenant, tenant)

              p =
                :loom_workflow.build(
                  options,
                  c,
                  Loom.Workflow.submission(definition, "run-#{n}", "run-#{n}", %{})
                )

              metadata =
                :loom_workflow.metadata(p)
                |> Map.merge(%{created_at: 1000 + n, finished_at: 1020 + n})

              p = project(p, status: :completed, planning_context: %{workflow: metadata})
              :ok = :loom_store.put(store, :projects, p)

              tenant == "visible" and
                authorize(:read, c, %{workflow_id: project(p, :id)}, %{}) == :allow
            end)

          expected = visible + added
          {:ok, page} = Loom.list(instance, context, query ++ [limit: 20, order: :created_desc])
          ^expected = page.aggregate.total
          true = length(page.workflows) == 20
          {:ok, aggregate} = Loom.aggregate(instance, context, query)
          ^expected = aggregate.total

          assigns = %{
            runs: page.workflows,
            aggregate: page.aggregate,
            base: "/loom",
            params: %{
              "q" => "",
              "status" => "",
              "after" => "",
              "from" => "1970-01-01T00:00:01",
              "to" => "1970-01-01T00:00:02"
            },
            next_cursor: page.next_cursor,
            has_more: page.has_more
          }

          {:ok, execution_page} =
            Loom.list(
              instance,
              context,
              query ++ [limit: 20, order: :created_desc, include_execution: true]
            )

          ^expected = execution_page.aggregate.total
          execution_status = execution_page.aggregate.execution.status

          true =
            execution_status ==
              if(expected * length(definition.steps) <= 10_000,
                do: :available,
                else: :query_limit_exceeded
              )

          execution_assigns = %{assigns | aggregate: execution_page.aggregate}
          execution_html = render_component(&Loom.Dashboard.Components.runs/1, execution_assigns)
          true = String.contains?(execution_html, "execution-capacity")
          html = render_component(&Loom.Dashboard.Components.runs/1, assigns)
          true = String.contains?(html, "aggregate-total")
          Process.sleep(1)
          :erlang.garbage_collect()

          narrow = [created_from_unix_ms: 1000 + count - 49, created_before_unix_ms: 1001 + count]
          {:ok, narrow_result} = Loom.aggregate(instance, context, narrow)
          true = narrow_result.total <= 50

          {:error, %{code: :query_limit_exceeded}} =
            Loom.aggregate(instance, context, query ++ [scan_limit: 25])

          sample = %{
            backend: backend,
            stored_workflows: count,
            authorized_workflows: expected,
            aggregate: timing(fn -> Loom.aggregate(instance, context, query) end),
            narrow_50_candidates: timing(fn -> Loom.aggregate(instance, context, narrow) end),
            bounded_refusal:
              timing(fn -> Loom.aggregate(instance, context, query ++ [scan_limit: 25]) end),
            list_with_aggregate:
              timing(fn ->
                Loom.list(instance, context, query ++ [limit: 20, order: :created_desc])
              end),
            execution_status: execution_status,
            list_with_execution:
              timing(fn ->
                Loom.list(
                  instance,
                  context,
                  query ++ [limit: 20, order: :created_desc, include_execution: true]
                )
              end),
            narrow_with_execution:
              timing(fn ->
                Loom.aggregate(instance, context, narrow ++ [include_execution: true])
              end),
            render_with_execution:
              timing(fn ->
                render_component(&Loom.Dashboard.Components.runs/1, execution_assigns)
              end),
            execution_response_bytes: byte_size(Jason.encode!(execution_page)),
            execution_html_bytes: byte_size(execution_html),
            render_20_rows:
              timing(fn -> render_component(&Loom.Dashboard.Components.runs/1, assigns) end),
            html_bytes: byte_size(html),
            response_bytes: byte_size(Jason.encode!(page)),
            stored_rows_external_bytes: :erlang.external_size(:loom_store.list(store, :projects)),
            store_memory_bytes: store_memory(store),
            mnesia_directory_bytes: if(backend == :mnesia, do: disk_bytes(root), else: 0)
          }

          {sample, {count, expected}}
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

  defp store_memory({:loom_store_ets, tables}) do
    Enum.reduce(tables, 0, fn {_, table}, bytes ->
      bytes + :ets.info(table, :memory) * :erlang.system_info(:wordsize)
    end)
  end

  defp store_memory({:loom_store_mnesia, _}) do
    :mnesia.system_info(:tables)
    |> Enum.reduce(0, fn table, bytes ->
      bytes + :mnesia.table_info(table, :memory) * :erlang.system_info(:wordsize)
    end)
  end

  defp disk_bytes(root) do
    Path.wildcard(Path.join(root, "**/*"))
    |> Enum.filter(&File.regular?/1)
    |> Enum.reduce(0, fn path, total -> total + File.stat!(path).size end)
  end
end

Loom.Dashboard.CohortCheck.run()
