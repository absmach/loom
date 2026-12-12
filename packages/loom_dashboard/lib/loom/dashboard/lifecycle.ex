# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Lifecycle do
  @moduledoc false
  use Phoenix.Component

  def load(socket, access) do
    with {:ok, status} <- read(socket.assigns.resolver, access, :status, %{}),
         {:ok, archives} <-
           read(socket.assigns.resolver, access, :archive_list, %{after_id: "", limit: 32}) do
      recovery =
        case read(socket.assigns.resolver, access, :restore_status, %{}) do
          {:ok, value} -> value
          _ -> %{state: :unavailable}
        end

      assign(socket,
        operations: Loom.Dashboard.Operations.load(socket.assigns.resolver, access),
        lifecycle: %{status: status, archives: archives, recovery: recovery},
        error: nil,
        run: nil,
        page_title: "Loom · Storage"
      )
    else
      {:error, error} ->
        assign(socket,
          lifecycle: nil,
          operations: nil,
          error: Map.get(error, :code, :unavailable),
          run: nil,
          page_title: "Loom · Storage"
        )
    end
  end

  # Remote hosts may supply this callback using Loom.Client.Lifecycle and a
  # credential resolved from access. Browser parameters never supply a credential.
  defp read(resolver, access, action, command) do
    if function_exported?(resolver, :service_client, 1) do
      Loom.Dashboard.Operations.call(resolver, access, :lifecycle, action, command)
    else
      if function_exported?(resolver, :lifecycle_read, 3),
        do: resolver.lifecycle_read(access, action, command),
        else: apply(Loom.Lifecycle, action, [access.instance, access.context, command])
    end
  rescue
    _ -> {:error, %{code: :unavailable}}
  end

  def value(map, key, default \\ nil)
  def value(nil, _key, default), do: default
  def value(map, key, default), do: Map.get(map, key, Map.get(map, Atom.to_string(key), default))

  defp display(nil), do: "—"
  defp display(value) when value in [:infinity, "infinity"], do: "Unlimited"
  defp display(true), do: "Yes"
  defp display(false), do: "No"
  defp display(value) when is_atom(value), do: value |> Atom.to_string() |> display()

  defp display(value) when is_binary(value),
    do: value |> String.replace("_", " ") |> String.capitalize()

  defp display(value), do: to_string(value)

  attr(:data, :map, required: true)

  def page(assigns) do
    status = assigns.data.status

    assigns =
      assign(assigns,
        quota: value(status, :account_usage),
        storage: value(status, :storage),
        usage: value(status, :usage),
        policy: value(status, :policy),
        imports: value(status, :imports, []),
        archives: value(assigns.data.archives, :entries, [])
      )

    ~H"""
    <section id="loom-storage" class="loom-storage-layout" aria-label="Storage lifecycle">
      <p
        :if={to_string(value(@storage, :database_tls)) == "off"}
        id="database-tls-off"
        class="loom-callout"
        role="status"
      >
        The database connection is not encrypted (<code>LOOM_PG_TLS=off</code>): Loom connects
        only while the database's every address is private.
      </p>
      <div class="loom-stats loom-storage-stats">
        <div class="loom-stat">
          <span>Hot workflows</span><strong>{display(value(@quota, :hot_workflows))}</strong>
          <small>Account total · limit {display(value(@policy, :max_hot_workflows))}</small>
        </div>
        <div class="loom-stat">
          <span>Retained identities</span><strong>{display(value(@quota, :workflows))}</strong>
          <small>Account total · limit {display(value(@policy, :max_workflows))}</small>
        </div>
        <div class="loom-stat">
          <span>Archived workflows</span><strong>{display(value(@storage, :archived_workflows))}</strong>
          <small>Selected workspace</small>
        </div>
        <div class="loom-stat">
          <span>Historical calls</span><strong>{display(value(@quota, :history_rows))}</strong>
          <small>Account total · limit {display(value(@policy, :max_history_rows))}</small>
        </div>
      </div>
      <section class="loom-panel loom-admin-card">
        <header>
          <h2>Retained usage</h2><span class="loom-badge">Selected workspace</span>
        </header>
        <p class="loom-muted">
          Totals include retained reservations. Unresolved usage stays visible until its outcome is known.
        </p>
        <dl class="loom-admin-facts">
          <div>
            <dt>Charged and reserved</dt><dd>
              {display(value(@usage, :total_microunits))} microunits
            </dd>
          </div>
          <div>
            <dt>Unresolved usage</dt><dd>{display(value(@usage, :unknown))}</dd>
          </div>
          <div>
            <dt>Held attempts</dt><dd>{display(value(@usage, :held_attempts))}</dd>
          </div>
          <div>
            <dt>Recovery authority</dt><dd>
              {display(value(@data.recovery, :state))} · epoch {display(value(@data.recovery, :epoch))}
            </dd>
          </div>
        </dl>
      </section>
      <div class="loom-storage-records">
        <section class="loom-panel">
          <div class="loom-panel-title">
            <h2>Archives</h2><span>Up to 32 records</span>
          </div>
          <div :if={@archives == []} class="loom-storage-empty">
            <Loom.Dashboard.Components.icon name="storage" />
            <h3>No archive records</h3><p>
              No archived workflow records are available in this workspace.
            </p>
          </div>
          <div :if={@archives != []} class="loom-table-scroll">
            <table id="loom-storage-archives" class="loom-table">
              <thead>
                <tr>
                  <th>Workflow</th><th>State</th><th>Archived bytes</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={archive <- @archives}>
                  <td>{value(archive, :workflow_id)}</td><td>{display(value(archive, :state))}</td><td>
                    {display(value(archive, :bytes))}
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
        <section class="loom-panel">
          <div class="loom-panel-title">
            <h2>Historical imports</h2><span>Up to 32 batches</span>
          </div>
          <div :if={@imports == []} class="loom-storage-empty">
            <Loom.Dashboard.Components.icon name="usage" />
            <h3>No import batches</h3><p>
              Imported history will appear here. Staged rows count toward spending only after activation.
            </p>
          </div>
          <div :if={@imports != []} class="loom-table-scroll">
            <table id="loom-storage-imports" class="loom-table">
              <thead>
                <tr>
                  <th>Batch</th><th>State</th><th>Rows received</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={batch <- @imports}>
                  <td>{value(batch, :batch_id)}</td><td>{display(value(batch, :state))}</td><td>
                    {display(value(batch, :received_rows))} / {display(value(batch, :expected_rows))}
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
          <p :if={@imports != []} class="loom-storage-table-note">
            Staged rows count toward spending only after activation.
          </p>
        </section>
      </div>
    </section>
    """
  end
end
