# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Run with mix run from packages/loom_client: this VM has no engine dependency.
alias Loom.Client.Worker, as: W

client = %{
  url: System.fetch_env!("LOOM_FIXTURE_URL"),
  token: System.fetch_env!("LOOM_WORKER_TOKEN")
}

checkpoint = System.fetch_env!("LOOM_WORKER_CHECKPOINT")
mode = System.fetch_env!("LOOM_WORKER_MODE")
run = System.fetch_env!("LOOM_WORKER_RUN")

wait = fn wait, tries ->
  case W.pending(client, %{"workflow_id" => run}) do
    {:ok, %{"attempts" => [attempt | _]}} ->
      attempt

    _ when tries > 0 ->
      Process.sleep(50)
      wait.(wait, tries - 1)

    other ->
      raise "no pending fixture: #{inspect(other)}"
  end
end

saved =
  if mode == "recover" do
    checkpoint |> File.read!() |> Jason.decode!()
  else
    attempt = wait.(wait, 100)

    identity = %{
      "workflow_id" => run,
      "attempt_id" => attempt["attempt_id"],
      "claim_id" => "fixture-" <> attempt["attempt_id"]
    }

    {:ok, claim} = W.claim(client, identity)
    {:ok, started} = W.start(client, identity)
    true = System.system_time(:millisecond) < started["lease_until_unix_ms"]
    {:ok, %{"cancel_requested" => false}} = W.heartbeat(client, Map.put(identity, "sequence", 1))
    envelope = claim["envelope"]
    mode_value = envelope["input"]["workflow"]["mode"]

    output =
      case mode_value do
        "code" -> %{"artifact" => "export const answer = 42;"}
        "text" -> %{"summary" => "Deterministic non-coding result"}
      end

    # Exclusive fixture effect creation, keyed by stable operation identity.
    effect = checkpoint <> ".effect"
    bytes = Jason.encode!(%{"operation_id" => envelope["operation_id"], "output" => output})
    :ok = File.write(effect, bytes, [:exclusive, :sync])

    completion =
      Map.merge(identity, %{
        "outcome" => "completed",
        "output" => output,
        "receipt_ref" => "fixture:" <> envelope["operation_id"]
      })

    saved = %{
      "identity" => identity,
      "completion" => completion,
      "step" => envelope["operation"],
      "effect" => effect
    }

    :ok = File.write(checkpoint, Jason.encode!(saved), [:exclusive, :sync])
    saved
  end

unless mode == "prepare" do
  # Discard the first reply deliberately; only an exact retransmission is allowed.
  {:ok, first} = W.complete(client, saved["completion"])
  {:ok, ^first} = W.complete(client, saved["completion"])
  :ok = File.write(checkpoint <> ".reply", Jason.encode!(first), [:sync])
end

IO.puts("worker fixture #{mode}: passed")
