# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

Code.require_file("pg6_database.exs", __DIR__)

defmodule PG6.Backup do
  alias DashboardHost.{Demo, EffectReceipts, Policy}

  def run(mode) do
    PG6.Database.start_host()
    file = Path.join(System.fetch_env!("LOOM_PG6_OUTPUT"), "backup-evidence.term")

    case mode do
      "seed" ->
        seed(file)

      "verify" ->
        verify(file)

      "late" ->
        {:ok, _} = Demo.submit("After recovery boundary", "success")
        :ok

      "live" ->
        File.write!(Path.join(System.fetch_env!("LOOM_PG6_OUTPUT"), "host-ready"), "ready")
        monitor = Process.monitor(Process.whereis(DashboardHost.Supervisor))

        receive do
          {:DOWN, ^monitor, :process, _, _} ->
            nil = Process.whereis(DashboardHost.Loom)
            {:error, %{code: :unavailable}} = Loom.list(DashboardHost.Loom, Demo.context())
            IO.puts("OWNERSHIP_LOST_HOST_STOPPED")
        after
          60_000 -> raise "primary interruption did not stop host"
        end
    end

    false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
    IO.puts("PG6_BACKUP_#{mode}_PASSED")
  end

  defp seed(file) do
    context = Demo.context()
    definition = Loom.Testing.fixture()

    command =
      Loom.Workflow.submission(definition, "backup-complete", "backup-complete", %{
        "title" => "Backup evidence",
        "mode" => "stream"
      })

    {:ok, receipt} = Loom.submit(DashboardHost.Loom, context, command)

    {:ok, gate} =
      Loom.Testing.await_status(
        DashboardHost.Loom,
        context,
        receipt.workflow_id,
        :waiting_for_approval
      )

    {:ok, decision} =
      Loom.Workflow.decision(gate, "accept", "backup-approve", :approve, "pending")

    decision = %{decision | receipt_ref: Policy.receipt(context, decision)}
    {:ok, decision_receipt} = Loom.decide_gate(DashboardHost.Loom, context, decision)

    {:ok, completed} =
      Loom.Testing.await_status(DashboardHost.Loom, context, receipt.workflow_id, :completed)

    attempt = hd(hd(completed.steps).attempts).attempt_id

    report = %{
      schema_version: 1,
      workflow_id: receipt.workflow_id,
      step_id: "draft",
      attempt_id: attempt,
      command_id: "backup-report",
      expected_revision: 0,
      reason: "Recorded before backup",
      measurements: %{
        schema_version: 1,
        status: :reported,
        counters: [%{name: "input_tokens", unit: "tokens", value: 175}]
      }
    }

    {:ok, report_receipt} = Loom.report_attempt(DashboardHost.Loom, context, report)
    {:ok, completed} = Loom.get(DashboardHost.Loom, context, receipt.workflow_id)

    {:ok, evidence} =
      Loom.attempt(DashboardHost.Loom, context, receipt.workflow_id, "draft", attempt)

    {:ok, events} = Loom.events(DashboardHost.Loom, context, receipt.workflow_id, limit: 100)

    {:postgres, pool} = DashboardHost.Storage.backend()
    {:ok, receiver} = Loom.Effects.open_receiver({:postgres, pool, "pg6-receiver"})
    {:ok, identity} = Loom.Effects.receiver_identity(receiver)
    {:ok, outbox} = Loom.Outbox.open({:postgres, pool, "pg6-outbox"}, %{retry_delay_ms: 0})
    envelope = envelope("completed-effect")
    %{outcome: :running} = accepted = EffectReceipts.start(envelope)
    ack = Map.put(accepted, :remote_ref, "pg6-remote")
    ^ack = EffectReceipts.remember_submission(envelope, ack)
    %{outcome: :completed} = effect = EffectReceipts.commit(envelope, %{"restored" => true})
    fenced = envelope("fenced-effect")
    %{outcome: :running} = EffectReceipts.start(fenced)
    %{outcome: :cancelled} = fence = EffectReceipts.cancel(fenced)
    queued_envelope = envelope("queued-effect")
    {:ok, queued} = Loom.Outbox.enqueue(outbox, queued_envelope, identity)
    pending = %{definition | name: "Interrupted before backup", steps: [hd(definition.steps)]}

    pending_command =
      Loom.Workflow.submission(pending, "backup-pending", "backup-pending", %{
        "title" => "Interrupted",
        "mode" => "wait",
        "delay_ms" => 600_000
      })

    {:ok, %{workflow_id: pending_id}} = Loom.submit(DashboardHost.Loom, context, pending_command)
    {:ok, _} = Loom.Testing.await_status(DashboardHost.Loom, context, pending_id, :running)

    saved = %{
      command: command,
      receipt: receipt,
      completed: completed,
      decision: decision,
      decision_receipt: decision_receipt,
      report: report,
      report_receipt: report_receipt,
      evidence: evidence,
      events: events,
      pending: pending_id,
      envelope: envelope,
      effect: effect,
      ack: ack,
      fenced: fenced,
      fence: fence,
      identity: identity,
      queued_envelope: queued_envelope,
      queued: queued
    }

    File.write!(file, :erlang.term_to_binary(saved))
    # Exit without graceful operation completion: recovered work must become uncertain.
    IO.puts("PG6_BACKUP_seed_PASSED")
    :erlang.halt(0)
  end

  defp verify(file) do
    saved = file |> File.read!() |> :erlang.binary_to_term([:safe])
    context = Demo.context()
    {:ok, completed} = Loom.get(DashboardHost.Loom, context, saved.completed.workflow_id)
    true = completed == saved.completed
    {:ok, receipt} = Loom.submit(DashboardHost.Loom, context, saved.command)
    true = receipt == saved.receipt
    {:ok, decision} = Loom.decide_gate(DashboardHost.Loom, context, saved.decision)
    true = decision == saved.decision_receipt

    {:ok, %{duplicate: true, revision: 1}} =
      Loom.report_attempt(DashboardHost.Loom, context, saved.report)

    {:ok, evidence} =
      Loom.attempt(
        DashboardHost.Loom,
        context,
        saved.completed.workflow_id,
        "draft",
        saved.report.attempt_id
      )

    true = evidence == saved.evidence

    {:ok, events} =
      Loom.events(DashboardHost.Loom, context, saved.completed.workflow_id, limit: 100)

    true = events == saved.events

    {:ok, %{status: :suspended, steps: [%{status: :uncertain}]}} =
      Loom.Testing.await_status(DashboardHost.Loom, context, saved.pending, :suspended)

    true = EffectReceipts.lookup(saved.envelope) == saved.effect
    true = EffectReceipts.submission(saved.envelope) == saved.ack
    %{"restored" => true} = EffectReceipts.document(saved.envelope)
    true = EffectReceipts.commit(saved.fenced, %{"late" => true}) == saved.fence
    nil = EffectReceipts.document(saved.fenced)
    {:postgres, pool} = DashboardHost.Storage.backend()
    {:ok, receiver} = Loom.Effects.open_receiver({:postgres, pool, "pg6-receiver"})
    {:ok, identity} = Loom.Effects.receiver_identity(receiver)
    true = identity == saved.identity
    {:ok, outbox} = Loom.Outbox.open({:postgres, pool, "pg6-outbox"}, %{retry_delay_ms: 0})
    {:ok, queued} = Loom.Outbox.inspect(outbox, saved.queued_envelope)
    true = queued == saved.queued
    {:ok, page} = Loom.list(DashboardHost.Loom, context)
    2 = page.aggregate.total
    :ok = Application.stop(:dashboard_host)
  end

  defp envelope(id) do
    {:ok, digest} = :loom_protocol.digest(:payload, %{schema_version: 1, value: %{}})

    %{
      schema_version: 1,
      instance_id: "pg6",
      scope: %{application: "host", tenant: "fixture", resource: "document"},
      workflow_id: id,
      task_id: "task",
      attempt_id: id,
      operation_id: id,
      generation: 1,
      operation: "write",
      operation_version: "1",
      effect: :idempotent_mutation,
      input: %{},
      input_digest: digest,
      deadline_unix_ms: System.system_time(:millisecond) + 86_400_000,
      max_output_bytes: 4096
    }
  end
end

[mode] = System.argv()
PG6.Backup.run(mode)
