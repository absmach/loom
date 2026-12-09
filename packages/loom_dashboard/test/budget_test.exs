# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.BudgetTest do
  use ExUnit.Case, async: true
  alias Loom.Dashboard.Budget

  defmodule Legacy do
    def bulk_actions(_), do: [:cancel, :retry]
    def capacity_actions(_), do: [:set_capacity]
    def outstanding_capacity_actions(_), do: [:set_outstanding_capacity]
    def authorize_action(_, _, _), do: :ok
  end

  defmodule Enabled do
    def budget_actions(_), do: [:set_budget]
    def authorize_action(_, _, _), do: :ok
  end

  defmodule MissingAuthority do
    def budget_actions(_), do: [:set_budget]
  end

  defmodule Malformed do
    def budget_actions(_), do: :set_budget
    def authorize_action(_, _, _), do: :ok
  end

  defmodule Broken do
    def budget_actions(_), do: throw(:unavailable)
    def authorize_action(_, _, _), do: :ok
  end

  test "budget requires its own explicit opt-in and an authority callback" do
    for host <- [Legacy, Enabled, MissingAuthority, Malformed, Broken],
        do: Code.ensure_loaded!(host)

    assert Budget.enabled?(Enabled, %{})

    for host <- [Legacy, MissingAuthority, Malformed, Broken] do
      refute Budget.enabled?(host, %{})
    end
  end
end
