# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Explicit live-cluster qualification. Run both phases in separate VMs; the
# configured namespace must be NEW and reserved for this qualification.
alias Airlock.Runner
alias Airlock.Runner.Kubernetes

[phase, output] = System.argv()
namespace = System.fetch_env!("AIRLOCK_QUAL_NAMESPACE")
true = String.starts_with?(namespace, "loom-s7-")
config = [namespace: namespace, kubeconfig: System.fetch_env!("KUBECONFIG"),
  image: System.fetch_env!("AIRLOCK_QUAL_IMAGE"),
  runtime_class: System.fetch_env!("AIRLOCK_QUAL_RUNTIME_CLASS")]
Application.put_env(:airlock, Kubernetes, config)
Application.put_env(:airlock, Runner, adapter: Kubernetes)
Kubernetes.forget_conn()
{:ok, _} = Airlock.Supervisor.start_link()

defmodule CleanupQualification do
  def await(id, remaining \\ 360)
  def await(_, 0), do: raise("cleanup remains unknown; retain namespace and investigate")
  def await(id, n) do
    case Airlock.Runner.Kubernetes.stopped(id) do
      {:ok, receipt} -> receipt
      :unknown -> Process.sleep(250); await(id, n - 1)
    end
  end
end

case phase do
  "stop" ->
    {:ok, conn} = K8s.Conn.from_file(Path.expand(System.fetch_env!("KUBECONFIG")))
    # Fails if this namespace already exists; never adopt or delete another run.
    {:ok, _} = K8s.Client.run(conn, K8s.Client.create(%{"apiVersion" => "v1", "kind" => "Namespace",
      "metadata" => %{"name" => namespace, "labels" => %{"app.kubernetes.io/managed-by" => "loom-s7-qualification"}}}))
    id = Airlock.UUID.generate()
    File.write!(output, Jason.encode!(%{result: "running", namespace: namespace, session_id: id}), [:exclusive])
    {:ok, session} = Runner.start_session(%{session_id: id, purpose: :generation, cleanup_evidence: true,
      resources: %{"limits" => %{"cpu" => "1", "memory" => "128Mi"}}, workspace: System.tmp_dir!()})
    :unknown = Kubernetes.stopped(id)
    # The writer is real and paused when deletion starts. A dead HTTP stream
    # cannot pass this check; only retained provider termination can.
    {:ok, handle} = Runner.stream(session, ["sh", "-c", "echo $$ > /workspace/writer.pid; while :; do echo tick >> /workspace/writes; sleep 1; done"])
    {:ok, %{status: 0}} = Runner.exec(session, ["sh", "-c", "while [ ! -s /workspace/writes ]; do sleep 1; done; kill -STOP $(cat /workspace/writer.pid)"])
    :unknown = Kubernetes.stopped(id)
    :ok = Runner.stop_session(session)
    receipt = CleanupQualification.await(id)
    Runner.close(handle)
    {:error, _} = Runner.start_session(%{session_id: id, purpose: :generation, cleanup_evidence: true})
    {:ok, ^receipt} = Kubernetes.stopped(id)
    # A final stop reclaims policy/lease now that the Pod is observed terminal.
    :ok = Runner.stop_session(session)
    File.write!(output, Jason.encode!(%{result: "stopped", namespace: namespace, session_id: id,
      receipt: receipt, paused_writer: true, repeat_creation: "refused", provider_calls: 0,
      tombstone: "retained; retire namespace authority before removal"}, pretty: true))

  "verify" ->
    report = Jason.decode!(File.read!(output))
    ^namespace = report["namespace"]
    {:ok, receipt} = Kubernetes.stopped(report["session_id"])
    ^receipt = report["receipt"]
    :unknown = Kubernetes.stopped(Airlock.UUID.generate())
    File.write!(output, Jason.encode!(Map.merge(report, %{"result" => "passed", "fresh_vm_receipt" => true}), pretty: true))
end
