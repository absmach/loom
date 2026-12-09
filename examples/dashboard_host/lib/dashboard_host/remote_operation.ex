# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.RemoteOperation do
  @moduledoc """
  Deterministic asynchronous adapter fixture. A host-owned task simulates remote
  processing and commits its draft/receipt with Loom.Effects. No network provider
  is invoked; production executors own remote delivery, idempotency and fencing.
  """
  @behaviour Loom.Operation

  @impl true
  def submit(envelope, _) do
    result = DashboardHost.EffectReceipts.start(envelope)

    acknowledgement =
      if result.outcome != :uncertain do
        DashboardHost.EffectReceipts.remember_submission(
          envelope,
          Map.put(result, :remote_ref, reference(envelope))
        )
      end

    if result.outcome == :running and acknowledgement do
      Task.Supervisor.start_child(DashboardHost.Fixtures, fn ->
        Process.sleep(300)

        DashboardHost.EffectReceipts.commit(envelope, %{
          "draft" => "Remote draft",
          "version" => "remote-v1"
        })
      end)
    end

    if envelope.input["workflow"]["mode"] == "remote_lost" do
      Loom.Operation.result(envelope, :uncertain, %{
        "reason" => "The submission response was lost."
      })
    else
      acknowledgement || unknown(envelope)
    end
  end

  @impl true
  def inspect(envelope, options) do
    if compatible?(envelope, options), do: evidence(envelope), else: unknown(envelope)
  end

  @impl true
  def cancel(envelope, _, options) do
    if compatible?(envelope, options),
      do:
        DashboardHost.EffectReceipts.cancel(envelope)
        |> Map.put(:remote_ref, reference(envelope))
        |> then(&DashboardHost.Operation.with_usage(envelope, &1)),
      else: unknown(envelope)
  end

  def evidence(envelope) do
    case DashboardHost.EffectReceipts.lookup(envelope) do
      nil ->
        unknown(envelope)

      result ->
        DashboardHost.Operation.with_usage(
          envelope,
          Map.put(result, :remote_ref, reference(envelope))
        )
    end
  end

  defp compatible?(envelope, options),
    do: Map.get(options, :loom_remote_ref, reference(envelope)) == reference(envelope)

  defp reference(envelope) do
    key = Map.take(envelope, [:instance_id, :scope, :operation_id, :generation])

    "remote-" <>
      Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(key, [:deterministic])),
        case: :lower
      )
  end

  defp unknown(envelope),
    do:
      Loom.Operation.result(envelope, :uncertain, %{
        "reason" => "No verified remote evidence is available."
      })
end
