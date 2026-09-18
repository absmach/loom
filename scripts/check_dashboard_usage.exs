# From packages/loom_dashboard: MIX_ENV=test mix run ../../scripts/check_dashboard_usage.exs
# Synthetic metadata and attempts only. No dispatch, providers, or preview hosts.
defmodule Loom.Dashboard.UsageCheck do
  require Record
  import Phoenix.LiveViewTest

  Record.defrecordp(
    :project,
    Record.extract(:project, from: "../../apps/loom_store/include/loom_store.hrl")
  )

  Record.defrecordp(
    :execution,
    Record.extract(:execution, from: "../../apps/loom_store/include/loom_store.hrl")
  )

  def authorize(:read, _, %{workflow_id: "wf-" <> <<first, _::binary>>}, _)
      when first in [?0, ?1], do: :deny

  def authorize(_, _, _, _), do: :allow

  def run do
    root = Path.join(System.tmp_dir!(), "loom-usage-#{System.system_time(:nanosecond)}")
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
        id: "usage-bench-#{backend}",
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
    definition = %{definition | steps: [hd(definition.steps)]}
    full = [created_from_unix_ms: 1000, created_before_unix_ms: 100_000, include_usage: true]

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

              w = :loom_workflow.metadata(p)
              w = %{w | created_at: 1000 + n, statuses: %{w.task_ids["draft"] => :uncertain}}
              p = project(p, status: :suspended, planning_context: %{workflow: w})
              :ok = :loom_store.put(store, :projects, p)

              for {state, index} <- Enum.with_index([:queued, :uncertain, :completed]) do
                :ok =
                  :loom_store.put(
                    store,
                    :executions,
                    execution(
                      id: "attempt-#{n}-#{index}",
                      project_id: project(p, :id),
                      task_id: w.task_ids["draft"],
                      status: state,
                      result:
                        Map.merge(
                          %{
                            capacity: %{reserved: true},
                            intent: %{operation_id: "attempt-#{n}-#{index}"},
                            budget: %{
                              reason: :admitted,
                              reserved_microunits: 20,
                              limit_microunits: 1_000_000,
                              workflow_limit_microunits: 1000
                            }
                          },
                          if(state == :completed, do: %{budget_usage: 7}, else: %{})
                        )
                    )
                  )
              end

              tenant == "visible" and
                authorize(:read, c, %{workflow_id: project(p, :id)}, %{}) == :allow
            end)

          expected = visible + added
          {:ok, result} = Loom.aggregate(instance, context, full)
          ^expected = result.total
          projection = result.usage

          if expected * 3 <= 10_000 do
            :available = projection.status
            true = projection.reserved_microunits == expected * 40
            true = projection.verified_usage_microunits == expected * 7
            true = projection.total_usage_microunits == :null
          else
            :query_limit_exceeded = projection.status
            false = Map.has_key?(projection, :verified_usage_microunits)
          end

          narrow = [
            created_from_unix_ms: 1000 + count - 49,
            created_before_unix_ms: 1001 + count,
            include_usage: true
          ]

          {:ok, narrowed} = Loom.aggregate(instance, context, narrow)
          true = narrowed.usage.verified_usage_microunits == narrowed.total * 7

          {:ok, %{usage: %{status: :query_limit_exceeded}}} =
            Loom.aggregate(instance, context, full ++ [attempt_scan_limit: 25])

          html =
            render_component(&Loom.Dashboard.Components.usage/1, usage: result.usage)

          sample = %{
            backend: backend,
            stored_workflows: count,
            stored_attempts: count * 3,
            authorized_workflows: expected,
            authorized_attempts: expected * 3,
            usage_status: projection.status,
            full_query: timing(fn -> Loom.aggregate(instance, context, full) end),
            narrow_query: timing(fn -> Loom.aggregate(instance, context, narrow) end),
            bounded_refusal:
              timing(fn ->
                Loom.aggregate(instance, context, full ++ [attempt_scan_limit: 25])
              end),
            render:
              timing(fn ->
                render_component(&Loom.Dashboard.Components.usage/1,
                  usage: result.usage
                )
              end),
            response_bytes: byte_size(Jason.encode!(result)),
            html_bytes: byte_size(html),
            store_memory_bytes: memory(store)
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

  defp memory({:loom_store_ets, tables}) do
    Enum.reduce(tables, 0, fn {_, table}, acc ->
      acc + :ets.info(table, :memory) * :erlang.system_info(:wordsize)
    end)
  end

  defp memory({:loom_store_mnesia, _}) do
    Enum.reduce(:mnesia.system_info(:tables), 0, fn table, acc ->
      acc + :mnesia.table_info(table, :memory) * :erlang.system_info(:wordsize)
    end)
  end
end

Loom.Dashboard.UsageCheck.run()
