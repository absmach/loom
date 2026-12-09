# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Disposable PG-5 target only. No live URL, provider, automatic seeding or dispatch.
"1" = System.fetch_env!("LOOM_PG_STAGING_TEST")
"loom_pg5_migration" = System.fetch_env!("LOOM_PG_DATABASE")
root = System.fetch_env!("LOOM_RESTORE_FIXTURE_ROOT") |> Path.expand()
true = File.regular?(Path.join(root, ".restore-fixture"))
saved = root |> Path.join("manifest.term") |> File.read!() |> :erlang.binary_to_term()
Application.put_env(:dashboard_host, :seed, false)
Application.put_env(:dashboard_host, :capacity, %{max_outstanding: 3})
Application.put_env(:dashboard_host, :budget_microunits, 70)
{:ok, _} = Application.ensure_all_started(:dashboard_host)
false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
{:postgres, pool} = DashboardHost.Storage.backend()
context = DashboardHost.Demo.context()
store = :loom_services.store(:loom_instance.options(DashboardHost.Loom))
{:ok, current} = Loom.get(DashboardHost.Loom, context, saved.completed.workflow_id)
:completed = current.status
true = current == saved.completed
{:ok, gate_receipt} = Loom.decide_gate(DashboardHost.Loom, context, saved.gate)
true = gate_receipt == saved.gate_receipt
{:ok, %{workflow_id: duplicate}} = Loom.submit(DashboardHost.Loom, context, saved.submission)
true = duplicate == saved.completed.workflow_id

{:ok, %{revision: 2, duplicate: true}} =
  Loom.report_attempt(DashboardHost.Loom, context, saved.report_command)

{:ok, tokens} = Loom.Testing.await_status(DashboardHost.Loom, context, saved.tokens, :suspended)
:suspended = tokens.status
attempt = hd(hd(tokens.steps).attempts).attempt_id

{:ok, artifact} =
  DashboardHost.Artifacts.download(
    %{instance: DashboardHost.Loom, context: context},
    %{workflow_id: saved.tokens, step_id: "draft", attempt_id: attempt}
  )

true = artifact == saved.artifact
{:ok, report} = Loom.attempt(DashboardHost.Loom, context, saved.tokens, "draft", attempt)
true = report.attempt_report == saved.attempt_report
true = report.measurements == saved.token_report
:cancelled = DashboardHost.EffectReceipts.lookup(saved.cancelled_intent).outcome

:cancelled =
  DashboardHost.EffectReceipts.commit(saved.cancelled_intent, %{"late" => true}).outcome

nil = DashboardHost.EffectReceipts.document(saved.cancelled_intent)
{:ok, paused} = Loom.schedule(DashboardHost.Loom, context, "migration-paused")
false = paused.enabled

other_options =
  :loom_instance.options(DashboardHost.Loom) |> Map.take([:operations, :authorization])

{:ok, other} =
  Loom.start_link(
    Map.merge(
      other_options,
      %{id: "restore-other", storage: {:postgres, pool}, budget_microunits: 70}
    )
  )

other_context = put_in(context, [:scope, :resource], "other-workspace")

{:ok, other_view} =
  Loom.Testing.await_status(other, other_context, saved.other.workflow_id, :suspended)

:suspended = other_view.status
{:error, %{code: :not_found}} = Loom.get(other, context, saved.completed.workflow_id)

true =
  length(:loom_store.list(store, :executions)) ==
    Enum.count(saved.tables.loom_scoped_records.rows, fn
      {:loom_scoped_record, {"dashboard-demo", :executions, _}, _, _} -> true
      _ -> false
    end)

:ok = GenServer.stop(other)
:ok = Application.stop(:dashboard_host)

IO.puts(
  "Imported host reopened: authority, receipts, reports, artifacts, isolation, paused schedules and conservative recovery passed"
)
