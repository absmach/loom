# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

Code.require_file("pg6_load_host.exs", __DIR__)
{:ok, _} = Application.ensure_all_started(:loom_elixir)
:ok = :loom_pg_vocabulary.prepare()
# A standalone verifier loads the shipped host/SDK atom vocabulary as startup does.
for app <- [:loom_elixir, :loom_dashboard, :dashboard_host] do
  {:ok, modules} = :application.get_key(app, :modules)
  :ok = :code.ensure_modules_loaded(modules)
end

Loom.Testing.fixture()
{:ok, connection} = :loom_pg_connection.open(PG6.Database.config())

defmodule PG6.Reconcile do
  def run(connection, after_id \\ "", count \\ 0, distributions \\ %{}) do
    sql = """
    SELECT w.workflow_id,w.payload,e.payload,a.payload,
      (SELECT count(*) FROM loom.events v WHERE v.instance_id=w.instance_id AND v.workflow_id=w.workflow_id),
      (SELECT count(*) FROM loom.workflow_commands c WHERE c.instance_id=w.instance_id AND c.workflow_id=w.workflow_id),
      (SELECT count(*) FROM loom.attempts x WHERE x.instance_id=w.instance_id AND x.workflow_id=w.workflow_id)
    FROM loom.workflows w JOIN loom.attempts e USING(instance_id,workflow_id)
    JOIN loom.activity a ON a.instance_id=e.instance_id AND a.attempt_id=e.attempt_id
    WHERE w.instance_id=$1 AND w.workflow_id>$2 AND convert_from(w.name,'UTF8') NOT LIKE 'Watched %'
    ORDER BY w.workflow_id LIMIT 100
    """

    {:ok, _, rows} = :loom_pg_connection.query(connection, sql, ["dashboard-demo", after_id])

    next =
      Enum.reduce(rows, distributions, fn {_id, p, e, a, events, commands, 1}, acc ->
        project = :loom_pg_records.decode(p)
        workflow = :loom_workflow.metadata(project)
        1 = length(workflow.definition.steps)
        2048 = byte_size(Jason.encode!(workflow.submission.input))
        execution = :loom_pg_records.decode(e)
        result = elem(execution, tuple_size(execution) - 1)
        0 = result.budget_usage
        2048 = byte_size(Jason.encode!(result.operation_result.output))
        activity = :loom_pg_records.decode(a) |> elem(2)

        %{
          revision: 1,
          history: [%{command_id: "pg6-model", revision: 1}],
          attribution: %{status: :reported, identities: [identity]}
        } =
          activity.attempt_report

        %{kind: "model", name: "pg6-local", source: "fixture"} = identity

        true = events > 0
        0 = commands

        Map.update(
          acc,
          "events=#{events},commands=#{commands},attempts=1,reports=1",
          1,
          &(&1 + 1)
        )
      end)

    case rows do
      [] -> %{workflows: count, distribution: next}
      _ -> run(connection, rows |> List.last() |> elem(0), count + length(rows), next)
    end
  end
end

try do
  result = PG6.Reconcile.run(connection)
  expected = System.fetch_env!("LOOM_LOAD_RECORDS") |> String.to_integer()
  ^expected = result.workflows
  File.write!(System.fetch_env!("LOOM_LOAD_RECORD_REPORT"), Jason.encode!(result, pretty: true))
after
  :epgsql.close(connection)
end
