# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Isolated, disposable database only. Each phase is invoked in a fresh VM.
"1" = System.fetch_env!("LOOM_S7_QUALIFICATION")
Ecto.Adapters.SQL.Sandbox.mode(Atomic.Repo, :auto)
{:ok, _} = Atomic.TestMetadata.start_link([])

defmodule AtomicCohortRecovery do
  alias Atomic.Repo
  alias Atomic.Orchestration.Jobs
  alias Atomic.Orchestration.Jobs.Job
  alias Atomic.Orchestration.Loom, as: Integration
  alias Atomic.Orchestration.Loom.{Binding, Command, Controls, Drain, Receiver}

  def run("seed", path) do
    owner = Ecto.UUID.generate()
    {:ok, tenant} = Atomic.Tenants.create_tenant(%{owner_entity_id: owner, status: "ready"})
    {:ok, %{revision: 1}} = Controls.configure(0, %{enabled: true, accounts: [owner],
      profile: "restart-cohort", workflow_version: "2", operator: "qualification", reason: "restart drill"})

    jobs = for kind <- ~w(generation publication rollback restore) do
      {:ok, app} = Atomic.Apps.create_app(%{tenant_id: tenant.id, name: "Cohort restart #{kind}"})
      {:ok, job} = Jobs.enqueue(kind, app.id, %{}, actor: owner, idempotency_key: kind <> app.id)
      "loom" = job.orchestration_owner
      binding = Repo.get!(Binding, job.id)
      command = Repo.get_by!(Command, job_id: job.id)
      grant = %{"resource_id" => app.id, "holder_id" => job.id, "fence" => 1,
        "expires_at_unix_ms" => System.system_time(:millisecond) + 300_000, "active" => false}
      {:ok, _} = Receiver.install(binding, grant, "fixture-" <> job.id)
      %{"job_id" => job.id, "command_id" => command.id, "body" => command.body}
    end

    File.write!(path, Jason.encode!(%{owner: owner, jobs: jobs}))
    IO.puts("PASS cohort accepted generation, publication, rollback and restore before VM exit")
  end

  def run("rollback", path) do
    state = Jason.decode!(File.read!(path))
    # Process config changes must never retarget an accepted request.
    Application.put_env(:atomic, Integration, mode: :isolated, profile: "wrong-profile", workflow_version: "99")
    1 = Controls.current().revision
    {:ok, %{revision: 2}} = Controls.rollback(1, "qualification", "rollback after restart")
    {:error, :stale_revision} = Controls.rollback(1, "stale-operator", "stale rollback")
    verify(state)
    report = Drain.report([state["owner"]])
    true = report.new_loom_routing_closed
    false = report.local_obligations_clear
    4 = report.checks.active_jobs.count
    4 = report.checks.commands.count
    4 = report.checks.effects.count
    File.write!(path <> ".drain.json", Jason.encode!(report, pretty: true))
    IO.puts("PASS fresh VM rollback retains owners, exact commands and restore fences; drain remains blocked")
  end

  def run("verify", path) do
    state = Jason.decode!(File.read!(path))
    %{revision: 2, enabled: false} = Controls.current()
    verify(state)
    Repo.transaction(fn -> %{owner: "atomic"} = Controls.route("generation", state["owner"]) end)
    IO.puts("PASS second restart retains rollback and all four original workflow bindings")
  end

  defp verify(state) do
    for saved <- state["jobs"] do
      job = Repo.get!(Job, saved["job_id"])
      "loom" = job.orchestration_owner
      %{profile: "restart-cohort", workflow_version: "2", cohort_revision: 1} = Repo.get!(Binding, job.id)
      command = Repo.get!(Command, saved["command_id"])
      true = command.body == saved["body"]
      {:error, {:already_locked, "loom"}} = Atomic.Orchestration.Leases.acquire(job.subject_id, "restore")
    end
    Jobs.reconcile()
    for saved <- state["jobs"], do: "queued" = Repo.get!(Job, saved["job_id"]).state
  end
end

jobs = Application.get_env(:atomic, Atomic.Orchestration.Jobs, [])
Application.put_env(:atomic, Atomic.Orchestration.Jobs, Keyword.put(jobs, :dispatch, :manual))
Application.put_env(:atomic, Atomic.Orchestration.Loom, mode: :isolated)
[phase, path] = System.argv()
AtomicCohortRecovery.run(phase, path)
