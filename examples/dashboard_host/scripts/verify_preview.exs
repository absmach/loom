# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Run only through scripts/check_preview_rollout.py against the owned preview.
defmodule DashboardHost.PreviewCheck do
  @instance DashboardHost.Loom
  @id "pg7-preview-smoke"
  @title "PG-7 PostgreSQL smoke"

  def query(sql) do
    {:postgres, pool} = DashboardHost.Storage.backend()

    {:ok, _, rows} =
      :loom_pg_pool.with_connection(pool, fn connection ->
        :loom_pg_connection.query(connection, sql, [])
      end)

    rows
  end

  def durable do
    for table <- ~w(loom.workflows loom.tasks loom.attempts loom.events loom.activity
                    loom.workflow_commands loom.effects public.dashboard_host_drafts),
        into: %{} do
      rows = query("SELECT row_to_json(t)::text FROM #{table} t ORDER BY row_to_json(t)::text")
      {table, %{count: length(rows), sha256: digest(rows)}}
    end
  end

  def digest(value),
    do:
      value
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

  def submission do
    definition =
      Loom.Testing.fixture()
      |> Map.put(:name, @title)
      |> put_in([:limits, :max_duration_ms], 3_600_000)
      |> put_in([:limits, :max_cost_microunits], 1000)
      |> update_in([:steps], fn steps ->
        Enum.map(steps, fn
          %{id: "draft"} = step -> %{step | operation: "fixture.effect"}
          step -> step
        end)
      end)

    Loom.Workflow.submission(definition, @id, "pg7-submit", %{
      "title" => @title,
      "mode" => "usage_late",
      "delay_ms" => 0
    })
  end

  def create(path, context) do
    # A failed/interrupted check leaves evidence and data intact for inspection.
    [{count}] = query("SELECT count(*) FROM loom.workflows")
    true = count in [0, 1]

    if count == 1 do
      expected = :loom_workflow.id("dashboard-demo", context.scope, @id)
      [{^expected}] = query("SELECT convert_from(workflow_id,'UTF8') FROM loom.workflows")
    end

    submit = submission()
    {:ok, submitted} = Loom.submit(@instance, context, submit)
    id = submitted.workflow_id
    [{^id}] = query("SELECT convert_from(workflow_id,'UTF8') FROM loom.workflows")

    waiting = await_gate(context, id, 600)

    attempt = hd(hd(waiting.steps).attempts).attempt_id

    report = %{
      schema_version: 1,
      workflow_id: id,
      step_id: "draft",
      attempt_id: attempt,
      command_id: "pg7-report",
      expected_revision: 0,
      reason: "PG-7 deterministic preview verification",
      attribution: %{
        status: :reported,
        identities: [
          %{kind: "model", name: "PG-7 synthetic model · no LLM", source: "Preview verifier"}
        ]
      },
      measurements: %{
        schema_version: 1,
        status: :reported,
        counters: [%{name: "input_tokens", unit: "tokens", value: 20}]
      }
    }

    {:ok, reported} = Loom.report_attempt(@instance, context, report)

    decision = approval(waiting, context)
    true = decision.receipt_ref == DashboardHost.Policy.receipt(context, decision)
    {:ok, approved} = Loom.decide_gate(@instance, context, decision)
    {:ok, _} = Loom.Testing.await_status(@instance, context, id, :completed, timeout: 30_000)

    saved = %{
      submit: submit,
      submitted: submitted,
      report: report,
      reported: reported,
      decision: decision,
      approved: approved,
      retained: retained(context, id, attempt),
      durable: durable()
    }

    File.write!(path, :erlang.term_to_binary(saved, [:deterministic]), [:exclusive])
    File.chmod!(path, 0o600)
    saved
  end

  def approval(%{status: :completed, workflow_id: id}, context) do
    # Recover an interrupted verifier from the immutable audit, never mint a new decision.
    {:ok, %{events: [event], has_more: false}} =
      Loom.events(@instance, context, id, types: ["workflow_gate_decided"])

    fields =
      for key <- [
            :gate_id,
            :candidate_digest,
            :evidence_digest,
            :policy_version,
            :receipt_ref,
            :command_id
          ],
          into: %{},
          do: {key, Map.fetch!(event.data, Atom.to_string(key))}

    "pg7-approve" = fields.command_id
    "approve" = event.data["decision"]

    Map.merge(fields, %{
      schema_version: 1,
      workflow_id: id,
      expected_revision: Map.fetch!(event.data, "expected_revision"),
      decision: :approve
    })
  end

  def approval(snapshot, context) do
    {:ok, decision} =
      Loom.Workflow.decision(snapshot, "accept", "pg7-approve", :approve, "pending")

    %{decision | receipt_ref: DashboardHost.Policy.receipt(context, decision)}
  end

  def await_gate(_, _, 0), do: raise("Preview gate timed out")

  def await_gate(context, id, remaining) do
    {:ok, snapshot} = Loom.get(@instance, context, id)

    case snapshot.status do
      status when status in [:waiting_for_approval, :completed] ->
        snapshot

      :suspended ->
        command = Loom.Workflow.resumption(snapshot, "pg7-resume-interrupted-check")

        case Loom.resume(@instance, context, command) do
          {:ok, _} -> :ok
          {:error, %{code: :stale_revision}} -> :ok
          error -> raise "Preview continuation failed: #{inspect(error)}"
        end

        Process.sleep(50)
        await_gate(context, id, remaining - 1)

      _ ->
        Process.sleep(50)
        await_gate(context, id, remaining - 1)
    end
  end

  def retained(context, id, attempt) do
    {:ok, snapshot} = Loom.get(@instance, context, id)
    :completed = snapshot.status
    [1, 1] = for step <- snapshot.steps, step.kind == :operation, do: step.attempt_count
    {:ok, evidence} = Loom.attempt(@instance, context, id, "draft", attempt)
    :completed = evidence.status
    %{revision: 1, history: [_], attribution: %{status: :reported}} = evidence.attempt_report
    [{"completed", payload}] = query("SELECT state,payload FROM loom.effects")
    {:ok, effect} = :loom_pg_codec.decode(payload)
    %{workflow_id: ^id, attempt_id: ^attempt, outcome: :completed, receipt_ref: receipt} = effect
    true = is_binary(receipt) and byte_size(receipt) > 0
    [{output}] = query("SELECT output FROM public.dashboard_host_drafts")
    {:ok, document} = :loom_pg_codec.decode(output)
    true = document == effect.output and document == evidence.output
    {:ok, events} = Loom.events(@instance, context, id)
    %{snapshot: snapshot, evidence: evidence, effect: effect, document: document, events: events}
  end

  def verify(saved, context) do
    true =
      saved.retained == retained(context, saved.submitted.workflow_id, saved.report.attempt_id)

    true = saved.durable == durable()
    true = saved.decision.receipt_ref == DashboardHost.Policy.receipt(context, saved.decision)
    # Report API marks a replay with duplicate=true; all other receipt fields stay exact.
    {:ok, submitted} = Loom.submit(@instance, context, saved.submit)
    true = submitted == saved.submitted
    {:ok, reported} = Loom.report_attempt(@instance, context, saved.report)
    true = reported == %{saved.reported | duplicate: true}
    {:ok, approved} = Loom.decide_gate(@instance, context, saved.decision)
    true = approved == saved.approved

    true =
      saved.retained == retained(context, saved.submitted.workflow_id, saved.report.attempt_id)

    true = saved.durable == durable()
  end

  def run(mode, output) do
    :postgres = Application.fetch_env!(:dashboard_host, :storage)
    false = Application.fetch_env!(:dashboard_host, :seed)
    nil = System.get_env("LOOM_PG_PASSWORD")
    nil = System.get_env("LOOM_PG_ADMIN_PASSWORD")
    false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
    %{store: {:loom_store_pg, _}} = :loom_instance.dependencies(@instance)

    [{"loom_runtime", "loom_preview", 9}] =
      query(
        "SELECT current_user,current_database(),(SELECT max(version) FROM loom.schema_migrations)"
      )

    [{false, false, false}] =
      query("SELECT rolsuper,rolcreatedb,rolcreaterole FROM pg_roles WHERE rolname=current_user")

    # Runtime deliberately has no access to the administrative host migration ledger.
    true = DashboardHost.PostgresEffects.ready?(elem(DashboardHost.Storage.backend(), 1))
    context = DashboardHost.Demo.context()
    path = Path.join(output, "replay.term")

    saved =
      case mode do
        "create" -> create(path, context)
        "restart" -> path |> File.read!() |> :erlang.binary_to_term([:safe])
      end

    verify(saved, context)

    result = %{
      result: "passed",
      phase: mode,
      pid: System.pid(),
      backend: "postgres",
      mnesia_running: false,
      core_schema: 9,
      role: "loom_runtime",
      workflow_id: saved.submitted.workflow_id,
      title: @title,
      attempt_id: saved.report.attempt_id,
      report_command_id: saved.report.command_id,
      report_revision: 1,
      approval_command_id: saved.decision.command_id,
      receipt_sha256: digest(saved.retained.effect),
      durable: saved.durable
    }

    File.write!(Path.join(output, mode <> ".json"), Jason.encode!(result, pretty: true))
    IO.puts("PREVIEW_SMOKE_READY #{mode}")
  end
end

[mode, output] = System.argv()
DashboardHost.PreviewCheck.run(mode, output)
