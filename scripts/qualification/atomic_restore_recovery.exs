# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Two fresh VMs. This proves a committed restore receipt survives loss of every
# local cache, not provider stop evidence (no sandbox is created by this drill).
"1" = System.fetch_env!("LOOM_S7_QUALIFICATION")
Ecto.Adapters.SQL.Sandbox.mode(Atomic.Repo, :auto)
{:ok, _} = Atomic.TestMetadata.start_link([])

defmodule AtomicRestoreRecovery do
  alias Atomic.{Apps, Repo, Versions}
  alias Atomic.Generation.Workspace
  alias Atomic.Orchestration.Jobs
  alias Atomic.Orchestration.Loom.{Binding, OperationRecord, Product, Receiver}
  alias Atomic.Versions.Restores

  def run("seed", path) do
    owner = Ecto.UUID.generate()
    Application.put_env(:atomic, Atomic.Orchestration.Loom, mode: :isolated,
      accounts: [owner], profile: "restore-restart", workflow_version: "2")
    {:ok, tenant} = Atomic.Tenants.create_tenant(%{owner_entity_id: owner, status: "ready"})
    {:ok, app} = Apps.create_app(%{tenant_id: tenant.id, name: "Restore receipt restart"})
    {:ok, app} = Apps.update_generation_app(app, %{preview_status: "verified"})
    dir = Workspace.dir_for(app.id)
    File.mkdir_p!(Path.join(dir, ".atomic"))
    File.write!(Path.join(dir, ".atomic/schema.json"), Jason.encode!(%{"format" => 1,
      "appId" => app.id, "objectGroup" => nil, "resourceKinds" => []}))
    File.write!(Path.join(dir, "version.txt"), "first")
    for args <- [["init"], ["config", "user.name", "Atomic Test"],
      ["config", "user.email", "test@example.test"], ["add", "-A"], ["commit", "-m", "first"]] do
      {_, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    end
    {:ok, first} = Versions.checkpoint_verified_turn(app, "First", owner)
    File.write!(Path.join(dir, "version.txt"), "second")
    :committed = Workspace.commit_changes(app.id)
    {:ok, _} = Versions.checkpoint_verified_turn(app, "Second", owner)
    {:ok, job} = Restores.request(app, first.id, owner)
    binding = Repo.get!(Binding, job.id)
    grant = %{"resource_id" => app.id, "holder_id" => job.id, "fence" => 1,
      "expires_at_unix_ms" => System.system_time(:millisecond) + 300_000, "active" => false}
    {:ok, _} = Receiver.install(binding, grant, "synthetic-install")
    grant = Map.put(grant, "active", true)
    {:ok, :ok} = Receiver.activate(binding, grant)
    record = Repo.insert!(%OperationRecord{id: Ecto.UUID.generate(), job_id: job.id,
      attempt_id: "synthetic-attempt", operation_id: "restore", operation: "atomic.restore",
      envelope_digest: "synthetic", state: "running", data: %{"grant" => grant}})
    {:ok, result} = Workspace.with_directory(app.id, path <> ".private", fn ->
      Restores.operation(job, binding, grant, record.id)
    end)
    nil = record.result
    3 = length(Versions.list_versions(app.id))
    File.write!(path, Jason.encode!(%{job_id: job.id, record_id: record.id, result: result}))
    File.rm_rf!(Path.dirname(dir))
    File.rm_rf!(path <> ".private")
    IO.puts("PASS restore effect committed with receipt; operation reply absent; all local caches removed")
  end

  def run("verify", path) do
    saved = Jason.decode!(File.read!(path))
    Application.put_env(:atomic, Atomic.Orchestration.Loom, mode: :disabled)
    job = Jobs.get_job!(saved["job_id"])
    binding = Repo.get!(Binding, job.id)
    record = Repo.get!(OperationRecord, saved["record_id"])
    nil = record.result
    :ok = Jobs.request_cancel(job)
    {:ok, result} = Restores.operation(job, binding, record.data["grant"], record.id)
    true = result == saved["result"]
    true = Product.recover_effect(record, binding)["output"] == result
    3 = length(Versions.list_versions(job.subject_id))
    false = Workspace.seeded?(job.subject_id)
    {:error, {:already_locked, "loom"}} = Atomic.Orchestration.Leases.acquire(job.subject_id, "restore")
    IO.puts("PASS fresh VM recovers exact committed result despite cancellation and disabled routing, without workspace or duplicate checkpoint; stop proof remains required")

    # This fixture never started a provider session. Explicitly retire its
    # synthetic grant before testing a cold preview-source reconstruction.
    {:ok, _} = Receiver.revoke(binding, record.data["grant"])
    Repo.update!(Ecto.Changeset.change(Jobs.get_job!(job.id), state: "succeeded"))
    lease_before = Repo.get(Atomic.Orchestration.Leases.Lease, job.subject_id)
    :ok = Restores.with_preview_workspace(Apps.get_app!(job.subject_id), fn _, restored_job, version, directory ->
      true = restored_job.id == job.id
      true = version.id == result["version_id"]
      "first" = File.read!(Path.join(directory, "version.txt"))
      true = Workspace.current_revision(job.subject_id) == version.revision
      :ok
    end)
    false = Workspace.seeded?(job.subject_id)
    ^lease_before = Repo.get(Atomic.Orchestration.Leases.Lease, job.subject_id)
    IO.puts("PASS cold restored-preview source rebuilt from its immutable bundle without a generation workspace or legacy lease")
  end
end

[phase, path] = System.argv()
Application.put_env(:atomic, Atomic.Orchestration.Jobs,
  Keyword.put(Application.get_env(:atomic, Atomic.Orchestration.Jobs, []), :dispatch, :manual))
Application.put_env(:atomic, Atomic.Entitlements, implementation: Atomic.Entitlements.Unlimited)
Application.put_env(:atomic, :generated_apps_dir, path <> ".apps")
Application.put_env(:atomic, :source_storage_backend, Atomic.SourceStorage.Local)
Application.put_env(:atomic, :source_storage, root: path <> ".objects")
AtomicRestoreRecovery.run(phase, path)
