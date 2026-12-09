# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.CapacityTest do
  use ExUnit.Case, async: true

  defmodule Policy do
    def authorize(action, _, _, %{table: table}) do
      if :ets.member(table, action), do: :deny, else: :allow
    end
  end

  defmodule Operation do
    def execute(envelope, %{owner: owner}) do
      send(owner, {:executed, envelope.attempt_id})
      Loom.Operation.result(envelope, :completed, %{})
    end
  end

  test "pause queues real work, resume admits it once and receipt replay cannot change a later limit" do
    table = :ets.new(:capacity_authority, [:public, :set])

    instance =
      start_supervised!(
        {Loom,
         id: "capacity-sdk",
         storage: :ets,
         authorization: %{module: Policy, options: %{table: table}},
         operations: %{
           {"fixture.draft", "1"} => %{
             module: Operation,
             options: %{owner: self()},
             effect: :read_only
           }
         }}
      )

    context = %{
      schema_version: 1,
      scope: %{application: "sdk", tenant: "tenant", resource: "workspace"},
      actor: %{id: "operator", authority_ref: "grant"}
    }

    assert {:ok, initial} = Loom.capacity(instance, context)
    assert initial.max_workers == 4
    command = Loom.Capacity.change(initial, "pause", 0, "Review queued work")
    assert {:ok, paused} = Loom.set_capacity(instance, context, command)
    definition = Loom.Testing.fixture()
    definition = %{definition | steps: [hd(definition.steps)]}
    submission = Loom.Workflow.submission(definition, "queued", "queued", %{})
    assert {:ok, %{workflow_id: id}} = Loom.submit(instance, context, submission)
    refute_receive {:executed, _}, 100
    assert {:ok, %{paused: true, revision: 1} = snapshot} = Loom.capacity(instance, context)
    resume = Loom.Capacity.change(snapshot, "resume", 1, "Allow reviewed work")
    assert {:ok, resumed} = Loom.set_capacity(instance, context, resume)
    assert_receive {:executed, _}, 1000
    assert {:ok, _} = Loom.Testing.await_status(instance, context, id, :completed)
    assert {:ok, ^paused} = Loom.set_capacity(instance, context, command)
    assert {:ok, ^resumed} = Loom.set_capacity(instance, context, resume)
    assert {:ok, ^paused} = Loom.capacity_result(instance, context, "pause")
    assert {:ok, %{max_workers: 1, revision: 2}} = Loom.capacity(instance, context)
    refute_receive {:executed, _}, 50

    assert {:error, %{code: :stale_revision}} =
             Loom.set_capacity(instance, context, %{command | command_id: "stale"})

    :ets.insert(table, {:manage_capacity, true})
    assert {:error, %{code: :forbidden}} = Loom.set_capacity(instance, context, resume)
    assert {:ok, ^resumed} = Loom.capacity_result(instance, context, "resume")
    :ets.insert(table, {:observe_capacity, true})
    assert {:error, %{code: :forbidden}} = Loom.capacity(instance, context)
    assert {:error, %{code: :forbidden}} = Loom.capacity_result(instance, context, "resume")
  end
end
