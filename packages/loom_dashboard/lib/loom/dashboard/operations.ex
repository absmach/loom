# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Operations do
  @moduledoc """
  Operator controls shared by embedded and remote hosts. A host may implement
  `service_client(access)` returning `{:ok, %{url: ..., token: ...}}`. Credentials
  are resolved for each request and never assigned to a LiveView or sent to a browser.
  """
  use Phoenix.Component
  alias Loom.Dashboard.{Access, Actions}

  def call(resolver, access, family, action, command) do
    result =
      if function_exported?(resolver, :service_client, 1) do
        with {:ok, client} <- resolver.service_client(access) do
          case family do
            :lifecycle -> apply(Loom.Client.Lifecycle, action, [client, command])
            :pools -> apply(Loom.Client.Pools, action, [client, command])
            :workers -> Loom.Client.Worker.inventory(client)
            :main -> apply(Loom.Client, action, [client])
          end
        end
      else
        case family do
          :lifecycle -> apply(Loom.Lifecycle, action, [access.instance, access.context, command])
          :pools -> apply(Loom.Pools, action, [access.instance, access.context, command])
          :workers -> Loom.Workers.inventory(access.instance, access.context, %{})
          :main -> apply(Loom, action, [access.instance, access.context])
        end
      end

    case result do
      {:ok, data} -> {:ok, wire(data)}
      other -> other
    end
  rescue
    _ -> {:error, %{code: :unavailable}}
  catch
    _, _ -> {:error, %{code: :unavailable}}
  end

  def load(resolver, access) do
    requests = [
      service: {:lifecycle, :service_status},
      recovery: {:lifecycle, :restore_status},
      namespace: {:lifecycle, :scope_status},
      workers: {:workers, :inventory},
      budget: {:main, :budget},
      capacity: {:main, :capacity},
      attention: {:main, :attention}
    ]

    data =
      Map.new(requests, fn {key, {family, action}} ->
        {key,
         case call(resolver, access, family, action, %{}) do
           {:ok, value} -> value
           _ -> nil
         end}
      end)

    pools =
      for name <- Enum.take(Map.get(access, :pool_names, []), 16) do
        case call(resolver, access, :pools, :get, %{pool: name}) do
          {:ok, value} -> value
          _ -> %{"pool" => name, "unavailable" => true}
        end
      end

    Map.put(data, :pools, pools)
  end

  def preview(socket, fields) do
    with true <- socket.assigns.live_action == :storage,
         true <-
           Enum.all?(fields, fn {k, v} ->
             k in ~w(action workflow_id receipt_ref) and is_binary(v) and byte_size(v) <= 256
           end),
         {:ok, access} <- Access.resolve(socket),
         {:ok, action, command, label} <- build(socket.assigns.resolver, access, fields) do
      pending = %{
        identity: Actions.identity(access),
        action: action,
        label: label,
        command:
          Map.put(
            command,
            :command_id,
            "operator-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
          )
      }

      assign(socket, operations_pending: pending, operations_notice: nil)
    else
      _ ->
        assign(socket,
          operations_pending: nil,
          operations_notice: "Unable to prepare this change. Refresh and check current access."
        )
    end
  end

  def confirm(%{assigns: %{operations_pending: nil}} = socket), do: socket

  def confirm(socket) do
    p = socket.assigns.operations_pending

    with {:ok, access} <- Access.resolve(socket),
         true <- socket.assigns.live_action == :storage and Actions.identity(access) == p.identity do
      case call(socket.assigns.resolver, access, :lifecycle, p.action, p.command) do
        {:ok, _} ->
          socket
          |> assign(
            operations_pending: nil,
            operations_notice: "Change recorded · #{p.command.command_id}"
          )
          |> Loom.Dashboard.Lifecycle.load(access)

        {:error, error} ->
          if unavailable?(error),
            do:
              assign(socket,
                operations_notice:
                  "Outcome unavailable. Confirm again to retry the identical command."
              ),
            else:
              socket
              |> assign(
                operations_pending: nil,
                operations_notice: "Change rejected. Review current state before trying again."
              )
              |> Loom.Dashboard.Lifecycle.load(access)
      end
    else
      _ ->
        assign(socket,
          lifecycle: nil,
          operations: nil,
          operations_pending: nil,
          operations_notice: "Current access no longer authorizes this workspace.",
          error: %{code: :forbidden}
        )
    end
  end

  defp build(r, a, %{"action" => state}) when state in ["draining", "open"] do
    with {:ok, current} <- call(r, a, :lifecycle, :service_status, %{}),
         do:
           {:ok, :service_configure,
            %{
              expected_revision: current["revision"],
              state: if(state == "open", do: :open, else: :draining)
            }, "Set service admission to #{state} (all applications)"}
  end

  defp build(r, a, %{"action" => action} = f)
       when action in ["restore_begin", "restore_reconcile", "restore_open"] do
    with {:ok, current} <- call(r, a, :lifecycle, :restore_status, %{}) do
      operation =
        %{
          "restore_begin" => :restore_begin,
          "restore_reconcile" => :restore_reconcile,
          "restore_open" => :restore_open
        }[action]

      command = %{expected_epoch: current["epoch"]}

      command =
        if operation == :restore_begin,
          do: command,
          else: Map.put(command, :receipt_ref, f["receipt_ref"])

      {:ok, operation, command, String.replace(action, "_", " ") <> " (all applications)"}
    end
  end

  defp build(r, a, %{"action" => "restore_settle", "workflow_id" => id, "receipt_ref" => ref}) do
    with {:ok, recovery} <- call(r, a, :lifecycle, :restore_status, %{}),
         {:ok, workflow} <- call(r, a, :lifecycle, :restore_preview, %{workflow_id: id}) do
      {:ok, :restore_settle,
       %{
         expected_epoch: recovery["epoch"],
         expected_revision: workflow["revision"],
         workflow_id: id,
         receipt_ref: ref
       }, "Settle verified interrupted workflow and close it as cancelled"}
    end
  end

  defp build(_, _, %{"action" => "scope_retire"}),
    do:
      {:ok, :scope_retire, %{},
       "Permanently retire this application, tenant and resource namespace"}

  defp build(_, _, %{"action" => "scope_expire"}),
    do:
      {:ok, :scope_expire, %{limit: 8},
       "Expire up to eight archived identities in this retired namespace"}

  defp build(_, _, _), do: {:error, :invalid_request}

  defp unavailable?(e),
    do:
      e[:code] in [:unavailable, "unavailable"] or e[:status] in [500, 502, 503, 504] or
        e[:reason] == :transport_error

  defp wire(true), do: true
  defp wire(false), do: false
  defp wire(nil), do: nil
  defp wire(:null), do: nil
  defp wire(v) when is_atom(v), do: Atom.to_string(v)
  defp wire(v) when is_map(v), do: Map.new(v, fn {k, val} -> {to_string(k), wire(val)} end)
  defp wire(v) when is_list(v), do: Enum.map(v, &wire/1)
  defp wire(v), do: v

  attr(:data, :map, required: true)
  attr(:pending, :map, default: nil)
  attr(:notice, :string, default: nil)

  def page(assigns) do
    ~H"""
    <section id="loom-operations" class="loom-storage-operations" aria-label="Service operations">
      <section class="loom-panel loom-admin-card">
        <header>
          <h2>Service operations</h2><span class="loom-badge">Operator controls</span>
        </header>
        <p class="loom-muted">
          Admission and recovery changes affect every application on this instance. Namespace changes affect only the selected workspace.
        </p>
        <div class="loom-storage-status-grid">
          <div>
            <span>Service admission</span><strong>{state_label(@data.service)}</strong><small>All applications</small>
          </div>
          <div>
            <span>Recovery authority</span><strong>{state_label(@data.recovery)}</strong><small>All applications</small>
          </div>
          <div>
            <span>Namespace</span><strong>{state_label(@data.namespace)}</strong><small>Selected workspace</small>
          </div>
        </div>
        <p :if={@notice} class="loom-storage-notice" role="status">{@notice}</p>
        <section :if={@pending} id="operations-confirmation" class="loom-storage-confirmation">
          <h3>Review change</h3><p>{@pending.label}</p>
          <dl class="loom-admin-facts">
            <div :for={{key, value} <- Enum.sort(@pending.command)}>
              <dt>{key |> to_string() |> String.replace("_", " ") |> String.capitalize()}</dt><dd>
                {value}
              </dd>
            </div>
          </dl>
          <div class="loom-storage-actions">
            <button class="loom-button loom-button-primary" phx-click="operations_confirm">Confirm change</button>
            <button class="loom-button" phx-click="operations_cancel">Cancel</button>
          </div>
        </section>
        <form
          :if={!@pending}
          id="operations-form"
          phx-submit="operations_preview"
          class="loom-admin-form loom-storage-form"
        >
          <label>Action<select name="operation[action]">
            <optgroup label="Service admission · all applications">
              <option value="draining">Drain service admission</option><option value="open">
                Open service admission
              </option>
            </optgroup>
            <optgroup label="Recovery · all applications">
              <option value="restore_begin">Close recovery authority</option><option value="restore_settle">
                Settle interrupted workflow
              </option>
              <option value="restore_reconcile">Reconcile restore evidence</option><option value="restore_open">
                Reopen recovery authority
              </option>
            </optgroup>
            <optgroup label="Namespace · selected workspace">
              <option value="scope_retire">Permanently retire namespace</option><option value="scope_expire">
                Expire archived identities
              </option>
            </optgroup>
          </select><small>Review the scope and details before confirming.</small></label>
          <label>Workflow for settlement<input
            name="operation[workflow_id]"
            maxlength="256"
            placeholder="Workflow ID"
          /><small>Only needed to settle an interrupted workflow.</small></label>
          <label>Verified recovery receipt<input
            name="operation[receipt_ref]"
            maxlength="256"
            placeholder="Receipt reference"
          /><small>Needed for settlement, reconciliation or reopening recovery.</small></label>
          <div class="loom-storage-actions">
            <button class="loom-button loom-button-primary">Review change</button>
          </div>
        </form>
      </section>
      <details
        id="storage-diagnostics"
        class="loom-panel loom-admin-card"
        phx-mounted={Phoenix.LiveView.JS.ignore_attributes("open")}
      >
        <summary>Inspect service reports</summary>
        <p class="loom-muted">
          Detailed budget, capacity, worker and attention reports returned by this instance.
        </p>
        <div class="loom-storage-reports">
          <section
            :for={
              {label, record} <- [
                {"Budget", @data.budget},
                {"Capacity", @data.capacity},
                {"Worker inventory", @data.workers},
                {"Attention", @data.attention}
              ]
            }
            class="loom-storage-report"
          >
            <h3>{label}</h3><p :if={is_nil(record)}>Unavailable with current access.</p>
            <.facts :if={record} value={record} />
          </section>
          <section :for={pool <- @data.pools} class="loom-storage-report">
            <h3>Pool {pool["pool"]}</h3><.facts value={pool} />
          </section>
        </div>
      </details>
    </section>
    """
  end

  defp state_label(record),
    do:
      ((record || %{})["state"] || "unavailable")
      |> String.replace("_", " ")
      |> String.capitalize()

  attr(:value, :any, required: true)

  def facts(assigns) do
    ~H"""
    <dl :if={is_map(@value)} class="loom-storage-facts">
      <div :for={{key, value} <- Enum.sort(@value)}>
        <dt>{key |> String.replace("_", " ") |> String.capitalize()}</dt><dd>
          <.facts value={value} />
        </dd>
      </div>
    </dl>
    <ul :if={is_list(@value)} class="loom-storage-fact-list">
      <li :for={value <- @value}><.facts value={value} /></li>
    </ul>
    <span :if={!is_map(@value) and !is_list(@value)}>{if is_nil(@value),
      do: "—",
      else: to_string(@value)}</span>
    """
  end
end
