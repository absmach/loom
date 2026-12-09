# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.OperationsTest do
  use ExUnit.Case, async: false
  alias Loom.Dashboard.Operations

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Host do
    def resolve(%{"state" => pid}), do: Agent.get(pid, & &1)
  end

  defmodule Remote do
    def resolve(%{"state" => pid}), do: Agent.get(pid, & &1)
    def service_client(%{client_state: pid}), do: Agent.get(pid, & &1)
  end

  setup do
    instance =
      start_supervised!(
        {Loom,
         storage: :ets,
         id: "operations-#{System.unique_integer([:positive])}",
         authorization: %{module: Policy, options: %{}}}
      )

    context = %{
      schema_version: 1,
      scope: %{application: "a", tenant: "b", resource: "runs"},
      actor: %{id: "operator", authority_ref: "host"}
    }

    access = %{instance: instance, context: context, title: "Workspace"}
    {:ok, state} = Agent.start_link(fn -> {:ok, access} end)

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        resolver: Host,
        host_session: %{"state" => state},
        params: %{},
        live_action: :storage,
        operations_pending: nil,
        access: access,
        operations_notice: nil
      }
    }

    %{socket: socket, state: state, access: access}
  end

  test "reviewed drain is durable and stale revision cannot silently overwrite", c do
    prepared = Operations.preview(c.socket, %{"action" => "draining"})
    assert prepared.assigns.operations_pending.command.expected_revision == 0
    applied = Operations.confirm(prepared)
    assert applied.assigns.operations_pending == nil
    assert applied.assigns.operations.service["state"] == "draining"

    assert {:ok, %{revision: 1, state: :draining}} =
             Loom.Lifecycle.service_status(c.access.instance, c.access.context, %{})

    stale = Operations.preview(c.socket, %{"action" => "open"})

    assert {:ok, _} =
             Loom.Lifecycle.service_configure(c.access.instance, c.access.context, %{
               command_id: "other",
               expected_revision: 1,
               state: :draining
             })

    rejected = Operations.confirm(stale)
    assert rejected.assigns.operations_notice =~ "rejected"
    assert rejected.assigns.operations.service["state"] == "draining"
  end

  test "revoked access clears operational data without invoking a reviewed command", c do
    prepared = Operations.preview(c.socket, %{"action" => "draining"})
    Agent.update(c.state, fn _ -> {:error, %{code: :forbidden}} end)
    denied = Operations.confirm(prepared)
    assert denied.assigns.operations_pending == nil
    assert denied.assigns.operations == nil

    assert {:ok, %{state: :open}} =
             Loom.Lifecycle.service_status(c.access.instance, c.access.context, %{})
  end

  test "remote credentials are resolved per call and unknown results retain the reviewed command",
       c do
    # Connection refusal is an unknown outcome; the reviewed command must survive.
    {:ok, client_state} =
      Agent.start_link(fn ->
        {:ok, %{url: "http://127.0.0.1:1", token: "private-token", timeout: 50}}
      end)

    access = Map.put(c.access, :client_state, client_state)
    Agent.update(c.state, fn _ -> {:ok, access} end)
    prepared = Operations.preview(c.socket, %{"action" => "draining"})

    remote = %{
      prepared
      | assigns: Map.merge(prepared.assigns, %{resolver: Remote, access: access})
    }

    retry = Operations.confirm(remote)
    assert retry.assigns.operations_pending == prepared.assigns.operations_pending
    refute inspect(retry.assigns) =~ "private-token"
    Agent.update(client_state, fn _ -> {:error, %{code: :forbidden}} end)

    assert {:error, %{code: :forbidden}} =
             Operations.call(Remote, access, :lifecycle, :service_status, %{})

    denied = Operations.confirm(retry)
    assert denied.assigns.operations_pending == nil
  end
end
