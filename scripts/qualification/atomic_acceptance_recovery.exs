# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Synthetic control-plane drill on the runner's owned disposable database.
# These fabricated review digests are NOT real provider or history evidence.
"1" = System.fetch_env!("LOOM_S7_QUALIFICATION")
Ecto.Adapters.SQL.Sandbox.mode(Atomic.Repo, :auto)
{:ok, _} = Atomic.TestMetadata.start_link([])

defmodule AtomicAcceptanceRecovery do
  alias Atomic.{Apps, Repo, Tenants, LoomAcceptanceFixture}
  alias Atomic.Orchestration.Jobs
  alias Atomic.Orchestration.Loom, as: Integration
  alias Atomic.Orchestration.Loom.{Acceptance, Binding, Command, Controls}

  def run("seed", path) do
    owner = Ecto.UUID.generate()
    {:ok, tenant} = Tenants.create_tenant(%{owner_entity_id: owner, status: "ready"})
    report = LoomAcceptanceFixture.report([owner], max_jobs: 2)
    config(report)
    {:ok, record} = Atomic.Release.accept_loom_evidence(Jason.encode!(report), "qualification", "synthetic only")
    previous = Controls.current()
    revision = if previous, do: previous.revision, else: 0
    {:ok, cohort} = Controls.configure(revision, %{enabled: true, accounts: [owner],
      profile: "accepted-test-profile", workflow_version: "2", acceptance_id: record.id,
      operator: "qualification", reason: "bounded restart drill"})
    {:ok, app} = Apps.create_app(%{tenant_id: tenant.id, name: "Acceptance restart"})
    {:ok, job} = Jobs.enqueue("generation", app.id, %{}, actor: owner, idempotency_key: app.id)
    "loom" = job.orchestration_owner
    binding = Repo.get!(Binding, job.id)
    command = Repo.get_by!(Command, job_id: job.id)
    File.write!(path, Jason.encode!(%{owner: owner, tenant: tenant.id, report: report,
      acceptance: record.id, revision: cohort.revision, job: job.id, app: app.id,
      command: command.body, profile: binding.profile}), [:exclusive])
    IO.puts("PASS acceptance and first budget debit committed before VM exit (synthetic)")
  end

  def run("race", path) do
    state = read(path)
    1 = Acceptance.admitted(state["acceptance"])
    apps = for n <- 1..2 do
      {:ok, app} = Apps.create_app(%{tenant_id: state["tenant"], name: "Budget race #{n}"})
      app
    end
    # Independent database connections compete for the one remaining debit.
    owners = Task.async_stream(apps, fn app ->
      {:ok, job} = Jobs.enqueue("generation", app.id, %{}, actor: state["owner"], idempotency_key: app.id)
      job.orchestration_owner
    end, max_concurrency: 2, timeout: 30_000) |> Enum.map(fn {:ok, owner} -> owner end) |> Enum.sort()
    ["atomic", "loom"] = owners
    2 = Acceptance.admitted(state["acceptance"])
    {:error, :admission_budget_exhausted} = Acceptance.status(state["acceptance"])
    verify(state)
    IO.puts("PASS concurrent fresh-VM admission consumes exactly the remaining budget")
  end

  def run("revoke", path) do
    state = read(path)
    {:ok, _} = Atomic.Release.revoke_loom_acceptance(state["acceptance"], "qualification", "synthetic receipt dispute")
    {:ok, cohort} = Atomic.Release.rollback_loom_cohort(state["revision"], "qualification", "stop admissions")
    false = cohort.enabled
    verify(state)
    report = Atomic.Release.loom_monitor()
    :acceptance_revoked = report.acceptance_status
    false = report.routing_open
    false = report.drain.local_obligations_clear
    File.write!(path <> ".monitor.json", Jason.encode!(report, pretty: true))
    IO.puts("PASS revocation and routing rollback preserve accepted work and visible drain")
  end

  def run("verify", path) do
    state = read(path)
    {:error, :acceptance_revoked} = Acceptance.status(state["acceptance"])
    {:ok, record} = Atomic.Release.accept_loom_evidence(Jason.encode!(state["report"], pretty: true), "qualification", "formatted replay")
    true = record.id == state["acceptance"]
    2 = Acceptance.admitted(record.id)
    %{enabled: false} = Controls.current()
    verify(state)
    IO.puts("PASS second restart retains revocation, lifetime budget and original commands")
  end

  defp read(path) do
    state = Jason.decode!(File.read!(path))
    config(state["report"])
    state
  end

  defp config(report), do: Application.put_env(:atomic, Integration,
    mode: :production, deployment_identity: report["activation"]["identity"])

  defp verify(state) do
    {:ok, duplicate} = Jobs.enqueue("generation", state["app"], %{}, actor: state["owner"], idempotency_key: state["app"])
    true = duplicate.id == state["job"]
    "loom" = duplicate.orchestration_owner
    binding = Repo.get!(Binding, duplicate.id)
    true = binding.profile == state["profile"] and binding.cohort_revision == state["revision"]
    true = Repo.get_by!(Command, job_id: duplicate.id).body == state["command"]
  end
end

jobs = Application.get_env(:atomic, Atomic.Orchestration.Jobs, [])
Application.put_env(:atomic, Atomic.Orchestration.Jobs, Keyword.put(jobs, :dispatch, :manual))
[phase, path] = System.argv()
AtomicAcceptanceRecovery.run(phase, path)
