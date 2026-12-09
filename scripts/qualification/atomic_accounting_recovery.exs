# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Each phase runs in a fresh Atomic VM against the harness-owned database.
# Receipts below are explicit synthetic provider measurements, not paid calls.
"1" = System.fetch_env!("LOOM_S7_QUALIFICATION")
Ecto.Adapters.SQL.Sandbox.mode(Atomic.Repo, :auto)
{:ok, _} = Atomic.TestMetadata.start_link([])

defmodule AtomicAccountingRecovery do
  import Ecto.Query
  alias Atomic.Repo
  alias Atomic.Orchestration.Loom, as: Integration

  alias Atomic.Orchestration.Loom.{
    Binding,
    Command,
    Gateway,
    GatewayCall,
    HTTP,
    Operations,
    OperationRecord,
    Relay,
    Resource
  }

  alias Loom.Client.Worker, as: W

  def configure do
    owner = "11111111-1111-4111-8111-111111111111"
    jobs = Application.get_env(:atomic, Atomic.Orchestration.Jobs, [])
    Application.put_env(:atomic, Atomic.Orchestration.Jobs, Keyword.put(jobs, :dispatch, :manual))

    Application.put_env(:atomic, Atomic.Entitlements,
      implementation: AtomicBilling.Atomic.Entitlements
    )

    Application.put_env(:atomic, Atomic.Orchestration.Budget, ceiling: [max_tokens: 1000])

    Application.put_env(:atomic, Integration,
      mode: :isolated,
      accounts: [owner],
      profile: "accounting-restart",
      workflow_version: "2",
      receiver_key: System.fetch_env!("LOOM_S7_RECEIVER_KEY"),
      credentials: fn _, _, role ->
        token =
          System.fetch_env!(
            if role == :worker, do: "LOOM_S7_WORKER_TOKEN", else: "LOOM_S7_APP_TOKEN"
          )

        {:ok, %{url: System.fetch_env!("LOOM_S7_URL"), token: token, http_adapter: HTTP}}
      end,
      model_limits: %{
        {"fixture", "fixture-model"} => %{
          max_tokens: 100,
          max_microunits: 100,
          max_request_bytes: 4096,
          max_output_tokens: 50
        }
      },
      resolution_authorizer: fn
        :qualified_reviewer, _ -> {:ok, "offline-reviewer"}
        _, _ -> :deny
      end
    )

    owner
  end

  def seed(path, owner) do
    AtomicBilling.Catalog.install()
    {:ok, tenant} = Atomic.Tenants.create_tenant(%{owner_entity_id: owner, status: "ready"})

    {:ok, app} =
      Atomic.Apps.create_app(%{tenant_id: tenant.id, name: "Accounting restart qualification"})

    {:ok, job} =
      Atomic.JobsFixtures.enqueue_as_owner(
        app,
        Atomic.Generation.Backend.Fake,
        :plan,
        "Offline accounting"
      )

    {:ok, _} = Relay.deliver(Repo.one!(from(c in Command, where: c.job_id == ^job.id)))
    binding = Repo.get!(Binding, job.id)
    {:ok, client} = Integration.client(binding, :worker)
    attempt = pending(client, binding.workflow_id, 200)

    identity = %{
      "workflow_id" => binding.workflow_id,
      "attempt_id" => attempt["attempt_id"],
      "claim_id" => Ecto.UUID.generate()
    }

    {:ok, claim} = W.claim(client, identity)
    {:ok, _} = W.start(client, identity)
    {:ok, {:new, record}} = Operations.begin(claim["envelope"])
    {:ok, grant} = Resource.acquire(binding, job, record)
    session = Loom.Airlock.Operation.session_id(claim["envelope"])
    command = Map.put(identity, "session_id", session)
    {:ok, _} = W.runtime_prepare(client, command)
    {:ok, _} = W.runtime_bound(client, command)

    {:ok, record} =
      Operations.started(record, session, %{"grant" => grant, "identity" => identity})

    call = %{
      call_id: Ecto.UUID.generate(),
      attempt_id: record.id,
      provider: "fixture",
      request_body: Jason.encode!(%{model: "fixture-model", max_tokens: 25})
    }

    :ok = Gateway.prepare_call(call)

    report =
      Map.merge(Map.take(call, [:call_id, :attempt_id, :provider]), %{
        model: "fixture-model",
        provider_request_id: "offline-" <> call.call_id,
        input_tokens: nil,
        output_tokens: 5,
        cache_read_tokens: 0,
        cache_write_tokens: 0,
        cost_micros: 20,
        usage_status: "unknown"
      })

    :ok = Gateway.capture_call(report)
    "unknown" = Repo.get!(GatewayCall, call.call_id).state
    # Accounting fixture has no provider process. Explicit fixture cleanup,
    # never presented as Kubernetes/provider stop qualification.
    {:ok, _} = W.runtime_stopped(client, Map.put(command, "receipt_ref", "process-free-fixture"))
    {:ok, _} = Resource.release(binding, record, grant)

    {:ok, _} =
      Operations.complete(
        record,
        record.data,
        %{"outcome" => "completed"},
        "process-free-fixture"
      )

    :ok = Gateway.release_settled()
    false = Repo.reload!(record).credits_released
    "held" = AtomicBilling.Reservations.for_run(record.id).state
    %{status: "pending", held: 1} = Atomic.Entitlements.drain_status([owner], 0)

    File.write!(
      path,
      Jason.encode!(%{
        record_id: record.id,
        owner: owner,
        call_id: call.call_id,
        original: Repo.get!(GatewayCall, call.call_id).report
      })
    )
  end

  def resolve(data) do
    row = Repo.get!(GatewayCall, data["call_id"])
    true = row.report == data["original"]

    evidence = %{
      "evidence_ref" => "synthetic-provider-export:" <> row.id,
      "reason" => "Restart fixture reviewed",
      "usage" => Map.put(data["original"], "input_tokens", 10)
    }

    # The harness stops Loom before this VM, so resolution must commit without
    # delivery and retain the original report for the next VM.
    {:ok, %{state: "received"}} = Gateway.resolve_call(row.id, evidence, :qualified_reviewer)
    :ok = Gateway.release_settled()
    false = Repo.get!(OperationRecord, data["record_id"]).credits_released
    %{status: "pending", held: 1} = Atomic.Entitlements.drain_status([data["owner"]], 0)
    "held" = AtomicBilling.Reservations.for_run(data["record_id"]).state
  end

  def settle(data) do
    %{delivered: 1} = Gateway.drain()
    :ok = Gateway.release_settled()
    false = Repo.get!(OperationRecord, data["record_id"]).credits_released
    %{rated: 1} = AtomicBilling.Rater.rate()
    :ok = Gateway.release_settled()
    verify(data)
  end

  def verify(data) do
    %{examined: 0} = Gateway.drain()
    %{rated: 0} = AtomicBilling.Rater.rate()
    :ok = Gateway.release_settled()
    row = Repo.get!(GatewayCall, data["call_id"])
    "settled" = row.state
    true = row.report == data["original"]
    true = Repo.get!(OperationRecord, data["record_id"]).credits_released
    "released" = AtomicBilling.Reservations.for_run(data["record_id"]).state
    id = data["record_id"]
    1 = Repo.aggregate(from(f in Atomic.Usage.Fact, where: f.attempt_id == ^id), :count)
    sequence = Repo.one!(from(f in Atomic.Usage.Fact, where: f.attempt_id == ^id, select: f.sequence))
    %{status: "clear", held: 0} = Atomic.Entitlements.drain_status([data["owner"]], sequence)
  end

  defp pending(_, _, 0), do: raise("no remote attempt")

  defp pending(client, id, remaining) do
    case W.pending(client, %{"workflow_id" => id}) do
      {:ok, %{"attempts" => [attempt | _]}} ->
        attempt

      _ ->
        Process.sleep(25)
        pending(client, id, remaining - 1)
    end
  end
end

owner = AtomicAccountingRecovery.configure()
[phase, path] = System.argv()

case phase do
  "seed" -> AtomicAccountingRecovery.seed(path, owner)
  "resolve" -> AtomicAccountingRecovery.resolve(Jason.decode!(File.read!(path)))
  "settle" -> AtomicAccountingRecovery.settle(Jason.decode!(File.read!(path)))
  "verify" -> AtomicAccountingRecovery.verify(Jason.decode!(File.read!(path)))
end

IO.puts("PASS accounting VM " <> phase)
