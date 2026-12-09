# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule RemoteHost.ExecutorInventory do
  @moduledoc "Read-only authenticated receiver health; no outbox delivery or effect inspection."
  @behaviour Loom.ExecutorInventory

  @impl true
  def snapshot(context, _options), do: RemoteHost.Sender.executor_snapshot(context)

  # Host-internal transport helper. Credentials stay with the sender, not in
  # engine instance/workflow configuration or the public observation report.
  def observe(context, config) do
    request = %{instance_id: "remote-host", scope: context.scope}

    with true <- context.scope == RemoteHost.context().scope,
         true <- RemoteHost.allowed?(:sender, :health),
         {:ok, %{executor_id: id, scope: scope} = row} <-
           RemoteHost.Wire.request(config, :health, request),
         true <- id == config.receiver_id and scope == context.scope,
         true <- RemoteHost.allowed?(:sender, :health) do
      {:ok,
       %{
         schema_version: 1,
         observed_at_unix_ms: System.os_time(:millisecond),
         executors: [row]
       }}
    else
      _ -> {:error, :unavailable}
    end
  end
end
