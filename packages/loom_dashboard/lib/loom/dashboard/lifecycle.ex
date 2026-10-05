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
          error: error,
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

  def value(map, key, default \\ nil),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key), default))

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
    <section id="loom-storage" class="loom-panel" aria-label="Storage lifecycle">
      <h2>Storage and recovery</h2>
      <p>
        Current workspace totals. Charges include retained reservations; unknown usage remains unresolved.
      </p>
      <dl>
        <dt>Account hot workflows</dt><dd>
          {value(@quota, :hot_workflows)} / {value(@policy, :max_hot_workflows)}
        </dd>
        <dt>Account retained identities</dt><dd>
          {value(@quota, :workflows)} / {value(@policy, :max_workflows)}
        </dd>
        <dt>Archived workflows</dt><dd>{value(@storage, :archived_workflows)}</dd>
        <dt>Account historical calls</dt><dd>
          {value(@quota, :history_rows)} / {value(@policy, :max_history_rows)}
        </dd>
        <dt>Charged and reserved microunits</dt><dd>{value(@usage, :total_microunits)}</dd>
        <dt>Unresolved usage</dt><dd>{if value(@usage, :unknown), do: "Yes", else: "No"}</dd>
        <dt>Held attempts</dt><dd>{value(@usage, :held_attempts)}</dd>
        <dt>Recovery authority</dt><dd>
          {value(@data.recovery, :state)} · epoch {value(@data.recovery, :epoch, "—")}
        </dd>
      </dl>
      <h3>Archives</h3>
      <p>First 32 archive records. Use the lifecycle API to page through the complete history.</p>
      <table id="loom-storage-archives">
        <thead>
          <tr>
            <th>Workflow</th><th>State</th><th>Archived bytes</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={archive <- @archives}>
            <td>{value(archive, :workflow_id)}</td><td>{value(archive, :state)}</td><td>
              {value(archive, :bytes)}
            </td>
          </tr>
        </tbody>
      </table>
      <h3>Historical imports</h3>
      <p>First 32 batches. Staged rows do not affect spending until activation.</p>
      <table id="loom-storage-imports">
        <thead>
          <tr>
            <th>Batch</th><th>State</th><th>Rows received</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={batch <- @imports}>
            <td>{value(batch, :batch_id)}</td><td>{value(batch, :state)}</td><td>
              {value(batch, :received_rows)} / {value(batch, :expected_rows)}
            </td>
          </tr>
        </tbody>
      </table>
    </section>
    """
  end
end
