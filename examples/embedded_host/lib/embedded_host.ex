# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule EmbeddedHost do
  @moduledoc "Runs the same fixture in two host-supervised Loom instances."

  def context do
    %{
      schema_version: 1,
      scope: %{application: "embedded-host", tenant: "demo", resource: "document"},
      actor: %{id: "demo-user", authority_ref: "fixture-grant"}
    }
  end

  def run do
    context = context()

    id =
      "demo-#{System.unique_integer([:positive, :monotonic])}-#{System.os_time(:microsecond)}"

    command = Loom.Workflow.submission(Loom.Testing.fixture(), id, id, %{})
    {:ok, a} = Loom.submit(EmbeddedHost.A, context, command)
    {:ok, b} = Loom.submit(EmbeddedHost.B, context, command)
    true = a.workflow_id != b.workflow_id
    {:error, %{code: :not_found}} = Loom.get(EmbeddedHost.B, context, a.workflow_id)

    {:ok, subscription} =
      Loom.subscribe(EmbeddedHost.A, context, a.workflow_id, limit: 2, interval: 10)

    try do
      {:ok, gate} =
        Loom.Testing.await_status(EmbeddedHost.A, context, a.workflow_id, :waiting_for_approval)

      {:ok, decision} =
        Loom.Workflow.decision(gate, "accept", "approve", :approve, "fixture-receipt")

      {:ok, _} = Loom.decide_gate(EmbeddedHost.A, context, decision)
      {:ok, _} = Loom.Testing.await_status(EmbeddedHost.A, context, a.workflow_id, :completed)

      {:ok, other} =
        Loom.Testing.await_status(EmbeddedHost.B, context, b.workflow_id, :waiting_for_approval)

      {:ok, _} =
        Loom.cancel(
          EmbeddedHost.B,
          context,
          Loom.Workflow.cancellation(other, "cancel", "demo finished")
        )

      {:ok, _} = Loom.Testing.await_status(EmbeddedHost.B, context, b.workflow_id, :cancelled)
      receive_completion(subscription, a.workflow_id, 0)
      :ok
    after
      if Process.alive?(subscription), do: GenServer.stop(subscription)
    end
  end

  defp receive_completion(subscription, workflow_id, previous) do
    receive do
      {:loom_events, ^subscription, events, cursor} ->
        true = Enum.all?(events, &(&1.workflow_id == workflow_id and &1.sequence > previous))
        :ok = Loom.Subscription.ack(subscription, cursor)

        if Enum.any?(events, &(&1.data["status"] == "completed")),
          do: :ok,
          else: receive_completion(subscription, workflow_id, cursor)

      {:loom_subscription_error, ^subscription, error} ->
        raise "subscription failed: #{inspect(error)}"
    after
      5_000 -> raise "completion event was not delivered"
    end
  end
end
