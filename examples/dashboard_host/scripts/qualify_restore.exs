# Qualification only: scripts/check_host_restore.py owns every database and backup.
# There is intentionally no command that restores an arbitrary host directory.
defmodule RestoreQualification do
  alias DashboardHost.{Demo, EffectReceipts, Policy}
  @settings :restore_fixture_host_settings
  @instance "dashboard-demo"

  def run(mode) do
    root = System.fetch_env!("LOOM_RESTORE_FIXTURE_ROOT") |> Path.expand()
    true = File.regular?(Path.join(root, ".restore-fixture"))
    dir = Application.fetch_env!(:mnesia, :dir) |> List.to_string() |> Path.expand()

    expected =
      case mode do
        "backup" -> "source"
        "corrupt" -> "corrupt"
        "partial" -> "partial"
        _ -> "restored"
      end

    true = dir == Path.join(root, expected)
    Application.put_env(:dashboard_host, :seed, false)
    Application.put_env(:dashboard_host, :capacity, %{max_outstanding: 3})
    Application.put_env(:dashboard_host, :budget_microunits, 70)
    backup = Path.join(root, "host.backup")
    manifest = Path.join(root, "manifest.term")

    case mode do
      "backup" ->
        empty!(dir)
        backup(backup, manifest)

      "restore" ->
        empty!(dir)
        # Trusted manifest created by this fixture, never an uploaded ETF payload.
        saved = manifest |> File.read!() |> :erlang.binary_to_term()
        :ok = :mnesia.install_fallback(String.to_charlist(backup), scope: :local)
        {:ok, _} = Application.ensure_all_started(:mnesia)
        :ok = :mnesia.wait_for_tables(Map.keys(saved.tables), 10_000)
        true = table_snapshot() == saved.tables
        verify(saved, root)

      "reopen" ->
        saved = manifest |> File.read!() |> :erlang.binary_to_term()
        reopen(saved, root)

      "partial" ->
        empty!(dir)
        saved = manifest |> File.read!() |> :erlang.binary_to_term()
        :ok = :mnesia.install_fallback(String.to_charlist(backup <> ".partial"), scope: :local)
        {:ok, _} = Application.ensure_all_started(:mnesia)

        :ok =
          :mnesia.wait_for_tables(
            Map.keys(saved.tables) -- [:dashboard_host_effect_receipts],
            10_000
          )

        false = table_snapshot() == saved.tables
        false = :dashboard_host_effect_receipts in :mnesia.system_info(:tables)
        nil = Process.whereis(DashboardHost.Loom)
        IO.puts("Incomplete host receipt inventory rejected by preflight before host startup")

      "corrupt" ->
        empty!(dir)
        broken = backup <> ".corrupt"
        File.write!(broken, "not a Mnesia backup")
        {:error, _} = :mnesia.install_fallback(String.to_charlist(broken), scope: :local)
        false = File.exists?(Path.join(dir, "FALLBACK.BUP"))
        nil = Process.whereis(DashboardHost.Loom)
        IO.puts("Corrupt backup rejected before host startup")
    end
  end

  defp empty!(dir) do
    case File.ls(dir) do
      {:error, :enoent} -> :ok
      {:ok, []} -> :ok
      _ -> raise "restore qualification requires an empty disposable directory"
    end

    File.mkdir_p!(dir)
  end

  defp start do
    {:ok, _} = Application.ensure_all_started(:dashboard_host)
  end

  defp backup(path, manifest) do
    start()
    context = Demo.context()

    {:atomic, :ok} =
      :mnesia.create_table(@settings, attributes: [:key, :value], disc_copies: [node()])

    {:atomic, :ok} =
      :mnesia.sync_transaction(fn ->
        :mnesia.write(
          {@settings, :receipt_key, Application.fetch_env!(:dashboard_host, :receipt_key)}
        )

        :mnesia.write({@settings, :unrelated_host_data, %{document: "host-owned", version: 9}})
      end)

    complete_submission = submission("same-command", "Completed backup", "success")

    {:ok, %{workflow_id: tokens}} =
      Loom.submit(
        DashboardHost.Loom,
        context,
        submission("tokens", "Token report backup", "stream")
      )

    _ = status(tokens, :waiting_for_approval)
    token_evidence = evidence(tokens)

    report_command = %{
      schema_version: 1,
      workflow_id: tokens,
      step_id: "draft",
      attempt_id: token_evidence.attempt_id,
      command_id: "restore-attribution",
      expected_revision: 0,
      reason: "Host attribution after completion",
      attribution: %{
        status: :reported,
        identities: [%{kind: "model", name: "restore-model", source: "fixture-host"}]
      }
    }

    {:ok, %{revision: 1}} = Loom.report_attempt(DashboardHost.Loom, context, report_command)

    report_command =
      report_command
      |> Map.delete(:attribution)
      |> Map.merge(%{
        command_id: "restore-correction",
        expected_revision: 1,
        reason: "Corrected final usage",
        measurements: %{
          schema_version: 1,
          status: :reported,
          counters: [%{name: "input_tokens", unit: "tokens", value: 125}]
        }
      })

    {:ok, %{revision: 2}} = Loom.report_attempt(DashboardHost.Loom, context, report_command)
    attempt_report = evidence(tokens).attempt_report
    token_report = evidence(tokens).measurements
    :reported = token_report.status
    evaluation = evidence(tokens).output["evaluation"]
    true = is_integer(evaluation["provenance"]["recorded_at_unix_ms"])
    true = Enum.any?(evaluation["provenance"]["environment"], &(&1["name"] == "Elixir"))

    {:ok, %{workflow_id: completed}} =
      Loom.submit(DashboardHost.Loom, context, complete_submission)

    completed_waiting = status(completed, :waiting_for_approval)

    {:ok, gate} =
      Loom.Workflow.decision(
        completed_waiting,
        "accept",
        "approved-before-backup",
        :approve,
        "pending"
      )

    gate = %{gate | receipt_ref: Policy.receipt(context, gate)}
    {:ok, gate_receipt} = Loom.decide_gate(DashboardHost.Loom, context, gate)
    completed_snapshot = status(completed, :completed)

    {:ok, %{workflow_id: resumed}} =
      Loom.submit(
        DashboardHost.Loom,
        context,
        submission("resumed", "Resumed backup", "uncertain")
      )

    {check, check_receipt} = reconcile(resumed, "checked-before-backup")
    before_resume = get(resumed)
    resume = Loom.Workflow.resumption(before_resume, "resumed-before-backup")
    {:ok, resume_receipt} = Loom.resume(DashboardHost.Loom, context, resume)
    resumed_snapshot = status(resumed, :waiting_for_approval)

    {:ok, %{workflow_id: cancelled}} =
      Loom.submit(
        DashboardHost.Loom,
        context,
        submission("cancelled", "Fenced backup", "external")
      )

    paused = status(cancelled, :suspended)
    attempt_id = hd(hd(paused.steps).attempts).attempt_id

    cancel =
      Loom.Workflow.effect_cancellation(paused, "draft", attempt_id, "fenced-before-backup")

    {:ok, cancel_receipt} = Loom.cancel_effect(DashboardHost.Loom, context, cancel)
    await(fn -> evidence(cancelled).status == :cancelled end)

    {:ok, %{workflow_id: unknown}} =
      Loom.submit(
        DashboardHost.Loom,
        context,
        submission("unknown", "Unknown backup", "external")
      )

    unknown_snapshot = status(unknown, :suspended)

    {:ok, %{workflow_id: remote}} =
      Loom.submit(
        DashboardHost.Loom,
        context,
        submission("remote", "Remote lost backup", "remote_lost")
      )

    remote_snapshot = status(remote, :suspended)
    remote_intent = intent(remote)
    await(fn -> match?(%{outcome: :completed}, EffectReceipts.lookup(remote_intent)) end)

    if System.get_env("LOOM_PG_MIGRATION_TEST") == "1" do
      {:ok, %{workflow_id: repair}} =
        DashboardHost.Demo.submit("Migration repair evidence", "repair_stalled")

      _ = status(repair, :failed)

      {:ok, %{workflow_id: failed}} =
        Loom.submit(
          DashboardHost.Loom,
          context,
          submission("migration-failed", "Failed migration", "fail")
        )

      _ = status(failed, :failed)

      {:ok, %{workflow_id: stopped}} =
        Loom.submit(
          DashboardHost.Loom,
          context,
          submission("migration-cancelled", "Cancelled migration", "success")
        )

      waiting = status(stopped, :waiting_for_approval)

      {:ok, _} =
        Loom.cancel(
          DashboardHost.Loom,
          context,
          Loom.Workflow.cancellation(waiting, "migration-stop", "Quiesce disposable fixture")
        )

      _ = status(stopped, :cancelled)

      schedule =
        Loom.Schedule.create(Loom.Testing.fixture(), "migration-paused", "migration-create", %{},
          interval_ms: 3_600_000,
          start_at_unix_ms: System.system_time(:millisecond) + 3_600_000,
          enabled: false,
          misfire: :skip,
          misfire_grace_ms: 1000,
          reason: "Retain paused schedule through migration"
        )

      {:ok, _} = Loom.create_schedule(DashboardHost.Loom, context, schedule)
    end

    # Same command in another instance and scope must remain isolated on restore.
    other = other_instance()
    other_context = other_context()
    {:ok, %{workflow_id: other_id}} = Loom.submit(other, other_context, complete_submission)

    {:ok, other_snapshot} =
      Loom.Testing.await_status(other, other_context, other_id, :waiting_for_approval)

    true = other_id != completed
    {:error, %{code: :not_found}} = Loom.get(other, context, completed)
    {:ok, store} = :loom_store.open(@instance)
    counter = :loom_store.next_event_id(store)
    {:ok, other_store} = :loom_store.open("restore-other")
    other_counter = :loom_store.next_event_id(other_store)

    data = %{
      tokens: tokens,
      token_report: token_report,
      attempt_report: attempt_report,
      report_command: report_command,
      evaluation: evaluation,
      artifact: artifact(tokens),
      completed: completed_snapshot,
      resumed: resumed_snapshot,
      unknown: unknown_snapshot,
      remote: remote_snapshot,
      cancelled: get(cancelled),
      other: other_snapshot,
      submission: complete_submission,
      gate: gate,
      gate_receipt: gate_receipt,
      check: check,
      check_receipt: check_receipt,
      resume: resume,
      resume_receipt: resume_receipt,
      cancel: cancel,
      cancel_receipt: cancel_receipt,
      counter: counter,
      other_counter: other_counter,
      cancelled_intent: intent(cancelled),
      remote_intent: remote_intent
    }

    # No admission, local work, inspection or host receipt writer survives this stop.
    # The external fixture is only a durable host row; there is no real remote worker.
    :ok = GenServer.stop(other)
    :ok = Application.stop(:dashboard_host)
    true = Application.started_applications() |> Enum.any?(fn {name, _, _} -> name == :mnesia end)
    tables = table_snapshot()
    :ok = :mnesia.backup(String.to_charlist(path))
    true = table_snapshot() == tables
    File.write!(manifest, :erlang.term_to_binary(Map.put(data, :tables, tables)))
    # A deliberately incomplete second artifact must fail preflight before the
    # host can create an empty receipt table and hide the missing backup component.
    {:atomic, :ok} = :mnesia.delete_table(:dashboard_host_effect_receipts)
    :ok = :mnesia.backup(String.to_charlist(path <> ".partial"))

    IO.puts(
      "Quiescent backup captured two instances, host receipts/fences, counters and complete table inventory"
    )
  end

  defp verify(saved, root) do
    start()
    fresh_telemetry!()
    restore_fixture_authority()
    context = Demo.context()
    true = evidence(saved.tokens).measurements == saved.token_report
    true = evidence(saved.tokens).attempt_report == saved.attempt_report

    {:ok, %{revision: 2, duplicate: true}} =
      Loom.report_attempt(DashboardHost.Loom, Demo.context(), saved.report_command)

    true = evidence(saved.tokens).output["evaluation"] == saved.evaluation
    true = artifact(saved.tokens) == saved.artifact

    {:ok, %{metrics: [%{total_value: 125}]}} =
      Loom.measurements(DashboardHost.Loom, context, saved.tokens, [
        %{name: "input_tokens", unit: "tokens"}
      ])

    true = get(saved.completed.workflow_id) == saved.completed
    resumed = get(saved.resumed.workflow_id)
    :suspended = resumed.status
    :interrupted = resumed.continuation.status
    1 = resumed.continuation.count
    true = Enum.take(resumed.steps, 2) == Enum.take(saved.resumed.steps, 2)
    true = resumed.continuation.deadline_unix_ms == saved.resumed.continuation.deadline_unix_ms
    true = get(saved.unknown.workflow_id) == saved.unknown
    true = get(saved.remote.workflow_id) == saved.remote
    true = get(saved.cancelled.workflow_id) == saved.cancelled
    :held = evidence(saved.unknown.workflow_id).capacity.status
    :reserved = evidence(saved.unknown.workflow_id).budget.status
    :reserved = evidence(saved.remote.workflow_id).budget.status
    :settled = evidence(saved.resumed.workflow_id).budget.status
    7 = evidence(saved.resumed.workflow_id).budget.usage_microunits

    {:ok, %{aggregate: %{usage: usage}}} =
      Loom.list(DashboardHost.Loom, context,
        search: saved.resumed.workflow_id,
        include_usage: true
      )

    7 = usage.verified_usage_microunits
    0 = usage.reserved_count
    7 = usage.total_usage_microunits

    # Restored receipts remain idempotent, and current authority still controls replay.
    :ok = Application.put_env(:dashboard_host, :allow_native_actions, false)
    {:error, %{code: :forbidden}} = Loom.resume(DashboardHost.Loom, context, saved.resume)
    :ok = Application.delete_env(:dashboard_host, :allow_native_actions)
    {:ok, receipt} = Loom.resume(DashboardHost.Loom, context, saved.resume)
    true = receipt == saved.resume_receipt
    :suspended = get(resumed.workflow_id).status
    {:ok, receipt} = Loom.reconcile(DashboardHost.Loom, context, saved.check)
    true = receipt == saved.check_receipt
    {:ok, receipt} = Loom.cancel_effect(DashboardHost.Loom, context, saved.cancel)
    true = receipt == saved.cancel_receipt
    {:ok, receipt} = Loom.decide_gate(DashboardHost.Loom, context, saved.gate)
    true = receipt == saved.gate_receipt
    {:ok, %{workflow_id: id}} = Loom.submit(DashboardHost.Loom, context, saved.submission)
    true = id == saved.completed.workflow_id

    {:error, %{code: :idempotency_conflict}} =
      Loom.submit(DashboardHost.Loom, context, %{saved.submission | input: %{}})

    true = get(saved.completed.workflow_id) == saved.completed

    :cancelled = EffectReceipts.lookup(saved.cancelled_intent).outcome
    :cancelled = EffectReceipts.commit(saved.cancelled_intent, %{"late" => true}).outcome
    nil = EffectReceipts.document(saved.cancelled_intent)
    :completed = EffectReceipts.lookup(saved.remote_intent).outcome

    {:atomic, [{@settings, :unrelated_host_data, %{document: "host-owned", version: 9}}]} =
      :mnesia.sync_transaction(fn -> :mnesia.read(@settings, :unrelated_host_data) end)

    other = other_instance()

    {:ok, other_run} =
      Loom.Testing.await_status(other, other_context(), saved.other.workflow_id, :suspended)

    :suspended = other_run.status
    true = Enum.take(other_run.steps, 2) == Enum.take(saved.other.steps, 2)
    {:error, %{code: :not_found}} = Loom.get(DashboardHost.Loom, context, saved.other.workflow_id)
    {:error, %{code: :not_found}} = Loom.get(other, other_context(), saved.completed.workflow_id)
    {:ok, store} = :loom_store.open(@instance)
    true = :loom_store.next_event_id(store) > saved.counter
    {:ok, other_store} = :loom_store.open("restore-other")
    true = :loom_store.next_event_id(other_store) > saved.other_counter

    # 7 verified + 7 cancelled + 20 unknown + 20 remote = 54 of 70 used/reserved.
    # There is one free outstanding slot, but not enough budget for another 20.
    {:ok, %{workflow_id: denied}} =
      Loom.submit(
        DashboardHost.Loom,
        context,
        submission("restore-denied", "Budget after restore", "external")
      )

    denied_snapshot = status(denied, :failed)
    :instance_budget_exhausted = hd(hd(denied_snapshot.steps).attempts).budget.reason
    {_, _} = reconcile(saved.remote.workflow_id, "inspect-restored-remote")
    remote_evidence = evidence(saved.remote.workflow_id)
    :recovered = remote_evidence.submission.status
    7 = remote_evidence.budget.usage_microunits
    1 = hd(get(saved.remote.workflow_id).steps).attempt_count
    fresh = Loom.Workflow.resumption(get(resumed.workflow_id), "resume-restored-work")
    {:ok, fresh_receipt} = Loom.resume(DashboardHost.Loom, context, fresh)
    final = status(resumed.workflow_id, :waiting_for_approval)
    true = Enum.take(final.steps, 2) == Enum.take(saved.resumed.steps, 2)
    2 = final.continuation.count

    File.write!(
      Path.join(root, "after-restore.term"),
      :erlang.term_to_binary(%{
        resume: fresh,
        receipt: fresh_receipt,
        counter: :loom_store.next_event_id(store)
      })
    )

    IO.puts(
      "Restored evidence, isolated scopes, authority, budgets and explicit continuation passed"
    )

    :erlang.halt(0, flush: false)
  end

  defp reopen(saved, root) do
    start()
    fresh_telemetry!()
    restore_fixture_authority()
    true = evidence(saved.tokens).measurements == saved.token_report
    true = evidence(saved.tokens).attempt_report == saved.attempt_report

    {:ok, %{revision: 2, duplicate: true}} =
      Loom.report_attempt(DashboardHost.Loom, Demo.context(), saved.report_command)

    true = evidence(saved.tokens).output["evaluation"] == saved.evaluation
    true = artifact(saved.tokens) == saved.artifact

    after_restore =
      root |> Path.join("after-restore.term") |> File.read!() |> :erlang.binary_to_term()

    resumed = get(saved.resumed.workflow_id)
    :suspended = resumed.status
    :interrupted = resumed.continuation.status
    2 = resumed.continuation.count
    true = Enum.take(resumed.steps, 2) == Enum.take(saved.resumed.steps, 2)
    true = resumed.continuation.deadline_unix_ms == saved.resumed.continuation.deadline_unix_ms
    {:ok, receipt} = Loom.resume(DashboardHost.Loom, Demo.context(), after_restore.resume)
    true = receipt == after_restore.receipt
    :suspended = get(resumed.workflow_id).status
    7 = evidence(saved.remote.workflow_id).budget.usage_microunits
    :held = evidence(saved.unknown.workflow_id).capacity.status
    :cancelled = EffectReceipts.lookup(saved.cancelled_intent).outcome
    {:ok, store} = :loom_store.open(@instance)
    true = :loom_store.next_event_id(store) > after_restore.counter
    IO.puts("Restored database reopened after abrupt exit without replay or replenished limits")
  end

  defp fresh_telemetry! do
    {:ok, %{status: :available, series: rows}} =
      Loom.telemetry(DashboardHost.Loom, Demo.context())

    true = Enum.all?(rows, &(&1.count == 0))
  end

  defp restore_fixture_authority do
    # Real hosts own durable credentials. This fixture stores its test HMAC key in
    # a host table so receipt replay is tested independently of key rotation.
    {:atomic, [{@settings, :receipt_key, key}]} =
      :mnesia.sync_transaction(fn -> :mnesia.read(@settings, :receipt_key) end)

    Application.put_env(:dashboard_host, :receipt_key, key)
  end

  defp table_snapshot do
    tables = :mnesia.system_info(:tables) -- [:schema]

    {:atomic, rows} =
      :mnesia.sync_transaction(fn ->
        Map.new(tables, fn table ->
          {table,
           %{
             attributes: :mnesia.table_info(table, :attributes),
             record_name: :mnesia.table_info(table, :record_name),
             storage_type: :mnesia.table_info(table, :storage_type),
             type: :mnesia.table_info(table, :type),
             index: :mnesia.table_info(table, :index),
             rows: :mnesia.foldl(fn row, acc -> [row | acc] end, [], table) |> Enum.sort()
           }}
        end)
      end)

    rows
  end

  defp other_instance do
    options =
      :loom_instance.options(DashboardHost.Loom) |> Map.take([:operations, :authorization])

    {:ok, pid} =
      Loom.start_link(
        Map.merge(options, %{id: "restore-other", storage: :mnesia, budget_microunits: 70})
      )

    Process.unlink(pid)
    pid
  end

  defp other_context, do: put_in(Demo.context(), [:scope, :resource], "other-workspace")

  defp get(id) do
    {:ok, snapshot} = Loom.get(DashboardHost.Loom, Demo.context(), id)
    snapshot
  end

  defp status(id, status) do
    {:ok, snapshot} = Loom.Testing.await_status(DashboardHost.Loom, Demo.context(), id, status)
    snapshot
  end

  defp evidence(id) do
    run = get(id)
    attempt_id = hd(hd(run.steps).attempts).attempt_id
    {:ok, result} = Loom.attempt(DashboardHost.Loom, Demo.context(), id, "draft", attempt_id)
    result
  end

  defp artifact(id) do
    run = get(id)

    target = %{
      workflow_id: id,
      step_id: "draft",
      attempt_id: hd(hd(run.steps).attempts).attempt_id
    }

    {:ok, report} =
      DashboardHost.Artifacts.download(
        %{instance: DashboardHost.Loom, context: Demo.context()},
        target
      )

    report
  end

  defp intent(id) do
    # Private row inspection belongs only to this persistence qualification fixture.
    {:ok, store} = :loom_store.open(@instance)
    {:ok, execution} = :loom_store.get(store, :executions, evidence(id).attempt_id)
    elem(execution, tuple_size(execution) - 1).intent
  end

  defp reconcile(id, command_id) do
    run = status(id, :suspended)

    command =
      Loom.Workflow.reconciliation(
        run,
        "draft",
        hd(hd(run.steps).attempts).attempt_id,
        command_id
      )

    {:ok, receipt} = Loom.reconcile(DashboardHost.Loom, Demo.context(), command)
    await(fn -> evidence(id).reconciliation.status == :checked end)
    :completed = evidence(id).status
    {command, receipt}
  end

  defp await(fun, remaining \\ 500)
  defp await(_, 0), do: raise("restore qualification timed out")

  defp await(fun, remaining) do
    if fun.(),
      do: :ok,
      else:
        (
          Process.sleep(10)
          await(fun, remaining - 1)
        )
  end

  defp submission(id, title, mode) do
    definition =
      Loom.Testing.fixture()
      |> Map.put(:name, title)
      |> put_in([:limits, :max_duration_ms], 3_600_000)
      |> put_in([:limits, :max_cost_microunits], 1000)

    definition =
      if mode in ["uncertain", "external", "remote_lost"] do
        update_in(definition, [:steps], fn steps ->
          Enum.map(steps, fn
            %{id: "draft"} = step ->
              %{
                step
                | operation:
                    if(mode == "remote_lost", do: "fixture.remote", else: "fixture.effect")
              }

            step ->
              step
          end)
        end)
      else
        definition
      end

    Loom.Workflow.submission(definition, id, id, %{"title" => title, "mode" => mode})
  end
end

[mode] = System.argv()
RestoreQualification.run(mode)
