# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.BulkTest do
  use ExUnit.Case, async: true
  alias Loom.Dashboard.Bulk

  defmodule LegacyHost do
    def actions(_, _), do: [:cancel]
    def authorize_action(_, _, _), do: :ok
  end

  defmodule Host do
    def bulk_actions(_), do: [:cancel]
    def actions(_, _), do: [:cancel]
    def authorize_action(_, _, _), do: :ok
  end

  defmodule BrokenHost do
    def bulk_actions(_), do: raise("unavailable policy")
    def authorize_action(_, _, _), do: :ok
  end

  defmodule MalformedHost do
    def bulk_actions(_), do: :cancel
    def authorize_action(_, _, _), do: :ok
  end

  test "bulk actions require explicit opt-in and fail closed on malformed host callbacks" do
    for host <- [LegacyHost, Host, BrokenHost, MalformedHost], do: Code.ensure_loaded!(host)
    refute Bulk.enabled?(LegacyHost, %{})
    refute Bulk.enabled?(BrokenHost, %{})
    refute Bulk.enabled?(MalformedHost, %{})
    assert Bulk.enabled?(Host, %{})
    refute Bulk.enabled?(Host, %{}, :retry)
    assert Bulk.operations(Host, %{}) == [:cancel]
    assert Bulk.eligible?(Host, %{}, %{status: :waiting_for_approval})
    refute Bulk.eligible?(Host, %{}, %{status: :completed})
    refute Bulk.eligible?(Host, %{}, %{status: :suspended})
  end
end
