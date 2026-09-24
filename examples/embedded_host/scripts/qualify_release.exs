# Evaluated by a fresh Git consumer's packaged release against a disposable database.
"1" = System.fetch_env!("LOOM_PG_EMBEDDED_TEST")
"loom_pg4_embedded_release" = System.fetch_env!("LOOM_PG_DATABASE")
{:ok, _} = Application.ensure_all_started(:embedded_host)
{:postgres, _} = EmbeddedHost.Storage.backend()
false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
{:error, :bad_name} = :code.lib_dir(:mnesia)
:non_existing = :code.which(:mnesia)

for module <- [
      :loom_store_mnesia,
      :loom_store_import,
      :loom_store_legacy,
      :loom_import,
      :loom_effects_mnesia,
      :loom_outbox_mnesia
    ] do
  :non_existing = :code.which(module)
end

for module <- [
      :loom_runtime_local,
      :loom_planner,
      :loom_repo_manager,
      :loom_context,
      :loom_code_api
    ] do
  :non_existing = :code.which(module)
end

[
  %{version: 1},
  %{version: 2},
  %{version: 3},
  %{version: 4},
  %{version: 5},
  %{version: 6},
  %{version: 7},
  %{version: 8},
  %{version: 9, sql: sql, checksum: checksum}
] = :loom_pg_migrations.manifest()

true = byte_size(sql) > 0 and byte_size(checksum) == 64
context = EmbeddedHost.context()
phase = System.fetch_env!("LOOM_EMBEDDED_RELEASE_PHASE")
evidence_path = System.fetch_env!("LOOM_EMBEDDED_RELEASE_EVIDENCE")

case phase do
  boot when boot in ["1", "2"] ->
    :ok = EmbeddedHost.run()

    for {instance, status} <- [{EmbeddedHost.A, :completed}, {EmbeddedHost.B, :cancelled}] do
      {:ok, %{workflows: runs}} = Loom.list(instance, context)
      true = length(runs) == String.to_integer(boot)
      true = Enum.all?(runs, &(&1.status == status))
    end

  "crash" ->
    evidence =
      for instance <- [EmbeddedHost.A, EmbeddedHost.B] do
        command =
          Loom.Workflow.submission(Loom.Testing.fixture(), "crash-gate", "crash-gate", %{})

        {:ok, receipt} = Loom.submit(instance, context, command)

        {:ok, gate} =
          Loom.Testing.await_status(instance, context, receipt.workflow_id, :waiting_for_approval)

        {instance, command, receipt, gate}
      end

    :ok = File.write(evidence_path, :erlang.term_to_binary(evidence))
    IO.puts("PostgreSQL release approval gates committed before abrupt halt")
    # Skip application/supervisor shutdown; recovery runs in a new OS process.
    :erlang.halt(73)

  "recover" ->
    evidence = evidence_path |> File.read!() |> :erlang.binary_to_term([:safe])

    for {instance, command, receipt, before_gate} <- evidence do
      {:ok, ^receipt} = Loom.submit(instance, context, command)

      {:ok, suspended} =
        Loom.Testing.await_status(instance, context, receipt.workflow_id, :suspended)

      true = Enum.take(suspended.steps, 2) == Enum.take(before_gate.steps, 2)
      true = suspended.continuation.eligible
      resume = Loom.Workflow.resumption(suspended, "recover-resume")
      {:ok, resumed_receipt} = Loom.resume(instance, context, resume)

      {:ok, gate} =
        Loom.Testing.await_status(instance, context, receipt.workflow_id, :waiting_for_approval)

      true = Enum.take(gate.steps, 2) == Enum.take(before_gate.steps, 2)
      true = List.last(gate.steps).gate == List.last(before_gate.steps).gate
      {:ok, ^resumed_receipt} = Loom.resume(instance, context, resume)
      other = if instance == EmbeddedHost.A, do: EmbeddedHost.B, else: EmbeddedHost.A
      {:error, %{code: :not_found}} = Loom.get(other, context, receipt.workflow_id)

      {:ok, decision} =
        Loom.Workflow.decision(gate, "accept", "recover-approve", :approve, "fixture-receipt")

      {:ok, _} = Loom.decide_gate(instance, context, decision)
      {:ok, _} = Loom.Testing.await_status(instance, context, receipt.workflow_id, :completed)
      {:ok, ^receipt} = Loom.submit(instance, context, command)
      {:ok, %{workflows: runs}} = Loom.list(instance, context)
      3 = length(runs)
    end
end

:ok = Application.stop(:embedded_host)
nil = Process.whereis(:embedded_host_postgres)
IO.puts("PostgreSQL embedded release phase #{phase} passed")
