# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule RemoteHost.Operation do
  @behaviour Loom.Operation
  @impl true
  def submit(envelope, _), do: RemoteHost.Sender.submit(envelope)
  @impl true
  def inspect(envelope, options), do: RemoteHost.Sender.inspect_remote(envelope, options)
  @impl true
  def cancel(envelope, _, options), do: RemoteHost.Sender.cancel(envelope, options)
end
