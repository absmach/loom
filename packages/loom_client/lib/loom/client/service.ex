# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.Service do
  @moduledoc "Minimal health probes; operator admission controls use Loom.Client.Lifecycle."
  def live(client), do: Loom.Client.Transport.request(client, :get, "/health/live", nil)
  def ready(client), do: Loom.Client.Transport.request(client, :get, "/health/ready", nil)
end
