# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.OutstandingCapacityTest do
  use ExUnit.Case, async: true
  alias Loom.Dashboard.OutstandingCapacity

  defmodule Legacy do
    def bulk_actions(_), do: [:cancel, :retry]
    def capacity_actions(_), do: [:set_capacity]
    def authorize_action(_, _, _), do: :ok
  end

  defmodule Enabled do
    def outstanding_capacity_actions(_), do: [:set_outstanding_capacity]
    def authorize_action(_, _, _), do: :ok
  end

  defmodule MissingAuthority do
    def outstanding_capacity_actions(_), do: [:set_outstanding_capacity]
  end

  defmodule Malformed do
    def outstanding_capacity_actions(_), do: :set_outstanding_capacity
    def authorize_action(_, _, _), do: :ok
  end

  defmodule Broken do
    def outstanding_capacity_actions(_), do: throw(:unavailable)
    def authorize_action(_, _, _), do: :ok
  end

  test "outstanding capacity requires its own explicit opt-in and an authority callback" do
    for host <- [Legacy, Enabled, MissingAuthority, Malformed, Broken],
        do: Code.ensure_loaded!(host)

    assert OutstandingCapacity.enabled?(Enabled, %{})

    for host <- [Legacy, MissingAuthority, Malformed, Broken] do
      refute OutstandingCapacity.enabled?(host, %{})
    end
  end
end
