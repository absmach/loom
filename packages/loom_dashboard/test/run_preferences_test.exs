# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.RunPreferencesTest do
  use ExUnit.Case, async: true
  alias Loom.Dashboard.{RunPreferences, RunListing}

  defmodule NarrowHost do
    def run_columns(_), do: ["updated", "revision", "payload", :created]
  end

  defmodule BrokenHost do
    def run_columns(_), do: raise("unavailable")
  end

  test "host and browser cannot introduce private columns or saved commands" do
    allowed = RunPreferences.allowed(NarrowHost, %{})
    assert Enum.map(allowed, &elem(&1, 0)) == ["updated", "revision"]
    assert RunPreferences.allowed(BrokenHost, %{}) == []

    assert RunPreferences.portable(
             %{
               "columns" => "payload,revision,updated",
               "view" => "usage",
               "q" => "audit",
               "workspace" => "other",
               "batch" => "receipt",
               "authority_ref" => "secret",
               "cursor" => "page",
               "status" => %{}
             },
             allowed
           ) == %{"columns" => "updated,revision", "view" => "usage", "q" => "audit"}

    assert RunPreferences.portable(%{"view" => %{}, "q" => String.duplicate("a", 257)}, []) == %{
             "view" => "all",
             "columns" => "none"
           }

    assert RunPreferences.encode(RunPreferences.columns(nil, RunPreferences.catalog())) ==
             "version,elapsed,created"

    assert RunPreferences.columns("", RunPreferences.catalog()) == []
    assert RunPreferences.columns(%{}, []) == []
  end

  test "namespaces separate host, instance, actor and scope without exposing authority" do
    access = %{
      instance: :one,
      context: %{scope: %{tenant: "a"}, actor: %{id: "user", authority_ref: "secret"}}
    }

    scope = RunPreferences.namespace("/loom", access)
    refute scope =~ "secret"

    for changed <- [
          %{access | instance: :two},
          put_in(access.context.scope.tenant, "b"),
          put_in(access.context.actor.id, "other")
        ],
        do: refute(RunPreferences.namespace("/loom", changed) == scope)

    refute RunPreferences.namespace("/other", access) == scope

    assert RunPreferences.namespace(
             "/loom",
             put_in(access.context.actor.authority_ref, "rotated")
           ) == scope
  end

  test "polling holds identities, updates retained rows and removes stale content" do
    before = [%{workflow_id: "a", name: "private", revision: 1}, %{workflow_id: "b", revision: 1}]
    incoming = [%{workflow_id: "c", revision: 1}, %{workflow_id: "b", revision: 2}]
    assert {rows, 2} = RunListing.reconcile(before, incoming)
    assert rows == [%{workflow_id: "a", outside_page: true}, %{workflow_id: "b", revision: 2}]
    assert {^rows, 2} = RunListing.reconcile(rows, incoming)
    assert {[], 1} = RunListing.reconcile([], [%{workflow_id: "c"}])
    assert RunListing.key(%{"q" => "one", "columns" => "revision"}) == %{"q" => "one"}
  end
end
