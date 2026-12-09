# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.Dev do
  @moduledoc """
  Virtual time and injected faults on a local development server
  (`mix loom.serve`); other servers answer 404.
  """
  def time(client), do: Loom.Client.Transport.request(client, :get, "/v1/dev/time", nil)

  @doc "Move the virtual clock forward by `ms`; every timer that becomes due fires."
  def advance_time(client, ms),
    do: Loom.Client.Transport.request(client, :post, "/v1/dev/time/advance", %{"ms" => ms})

  @doc """
  Jump the virtual clock to the next armed timer. With `workflow_id`, only while
  that run waits on time alone (a sleep, backoff or refill), so a wait for a
  signal, answer or approval is never timed out.
  """
  def skip_time(client, workflow_id \\ nil) do
    body = if workflow_id, do: %{"workflow_id" => workflow_id}, else: %{}
    Loom.Client.Transport.request(client, :post, "/v1/dev/time/skip", body)
  end

  @doc """
  Inject a fault (`Loom.Testing.inject_fault/2`), as JSON: for example
  `%{"kind" => "crash", "key" => "charge", "at" => "after_call"}`.
  """
  def inject_fault(client, fault),
    do: Loom.Client.Transport.request(client, :post, "/v1/dev/faults", fault)

  @doc "The injected faults, each with how often it fired."
  def faults(client), do: Loom.Client.Transport.request(client, :get, "/v1/dev/faults", nil)

  @doc "Remove every injected fault."
  def clear_faults(client),
    do: Loom.Client.Transport.request(client, :post, "/v1/dev/faults/clear", %{})
end
