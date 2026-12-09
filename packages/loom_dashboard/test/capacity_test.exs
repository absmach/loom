# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.CapacityTest do
  use ExUnit.Case, async: true
  alias Loom.Dashboard.Capacity

  defmodule Legacy do
    def bulk_actions(_), do: [:cancel, :retry]
    def authorize_action(_, _, _), do: :ok
  end

  defmodule Enabled do
    def capacity_actions(_), do: [:set_capacity]
    def authorize_action(_, _, _), do: :ok
  end

  defmodule MissingAuthority do
    def capacity_actions(_), do: [:set_capacity]
  end

  defmodule Malformed do
    def capacity_actions(_), do: :set_capacity
    def authorize_action(_, _, _), do: :ok
  end

  defmodule Broken do
    def capacity_actions(_), do: throw(:unavailable)
    def authorize_action(_, _, _), do: :ok
  end

  test "capacity requires its own explicit opt-in and an authority callback" do
    for host <- [Legacy, Enabled, MissingAuthority, Malformed, Broken],
        do: Code.ensure_loaded!(host)

    assert Capacity.enabled?(Enabled, %{})

    for host <- [Legacy, MissingAuthority, Malformed, Broken] do
      refute Capacity.enabled?(host, %{})
    end
  end
end
