# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.SearchBulk do
  @moduledoc false
  # Act on every run the list's current filters select (Loom.bulk_select/3):
  # preview the count and the first runs, give a reason, confirm. Offered for
  # operations the host lists in `bulk_actions/1`; each batch is authorized with
  # `authorize_action(:bulk_select, access, command)`, and each run's own command
  # with its usual authority by Loom.
  use Phoenix.Component
  alias Loom.Dashboard.{Access, Actions}

  @operations [:cancel, :pause, :unpause]
  @limit 100

  def empty,
    do: %{operations: [], operation: nil, preview: nil, command: nil, result: nil, notice: nil}

  def reset(socket), do: assign(socket, search_bulk: empty())

  def load(socket, access) do
    resolver = socket.assigns.resolver
    state = socket.assigns[:search_bulk] || empty()

    offered =
      if function_exported?(resolver, :bulk_actions, 1) and
           function_exported?(resolver, :authorize_action, 3) do
        case resolver.bulk_actions(access) do
          list when is_list(list) -> Enum.filter(@operations, &(&1 in list))
          _ -> []
        end
      else
        []
      end

    assign(socket, search_bulk: %{state | operations: offered})
  rescue
    _ -> reset(socket)
  end

  # The list's filters as a bulk selection: always its creation range, and its
  # text search and status when set.
  def selection(params) do
    with {:ok, from} <- time(params["from"]),
         {:ok, before} <- time(params["to"]),
         true <- from < before do
      base = %{created_from_unix_ms: from, created_before_unix_ms: before}
      base = if params["q"] in [nil, ""], do: base, else: Map.put(base, :search, params["q"])

      case Enum.find(Loom.Dashboard.Components.statuses(), &(to_string(&1) == params["status"])) do
        nil -> {:ok, base}
        status -> {:ok, Map.put(base, :status, status)}
      end
    else
      _ -> :error
    end
  end

  defp time(value) when is_binary(value) do
    value = if byte_size(value) == 16, do: value <> ":00", else: value

    case NaiveDateTime.from_iso8601(value) do
      {:ok, t} -> {:ok, t |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:millisecond)}
      _ -> :error
    end
  end

  defp time(_), do: :error

  def event("search_bulk_preview", %{"operation" => requested}, socket) do
    state = socket.assigns.search_bulk

    with operation when not is_nil(operation) <-
           Enum.find(state.operations, &(to_string(&1) == requested)),
         {:ok, access} <- current_access(socket),
         {:ok, selection} <- selection(socket.assigns.params),
         {:ok, preview} <-
           Loom.bulk_preview(access.instance, access.context, %{
             operation: operation,
             selection: selection,
             limit: @limit
           }) do
      assign(socket,
        search_bulk: %{
          state
          | operation: operation,
            preview: Map.put(preview, :selection, selection),
            command: nil,
            result: nil,
            notice: nil
        }
      )
    else
      _ -> notice(socket, "The search could not be previewed. Check the filters and access.")
    end
  end

  def event("search_bulk_confirm", %{"search_bulk" => %{"reason" => reason}}, socket) do
    state = socket.assigns.search_bulk
    reason = String.trim(reason || "")

    with %{selection: selection} <- state.preview,
         true <- byte_size(reason) in 1..4096 or {:error, :invalid_reason},
         {:ok, access} <- current_access(socket) do
      command =
        state.command ||
          %{
            schema_version: 1,
            command_id:
              "dashboard-bulk-" <>
                Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false),
            reason: reason,
            operation: state.operation,
            selection: selection,
            limit: @limit
          }

      case socket.assigns.resolver.authorize_action(:bulk_select, access, command) do
        :ok -> send_batch(socket, access, command)
        _ -> notice(socket, Actions.error(:forbidden))
      end
    else
      {:error, :invalid_reason} -> notice(socket, Actions.error(:invalid_reason))
      _ -> notice(socket, "Preview the search again before confirming.")
    end
  rescue
    _ -> notice(socket, Actions.error(:forbidden))
  end

  # A batch that ran out of time is continued with the same command.
  def event("search_bulk_continue", _, socket) do
    state = socket.assigns.search_bulk

    with %{} = command <- state.command, {:ok, access} <- current_access(socket) do
      send_batch(socket, access, command)
    else
      _ -> socket
    end
  end

  def event("search_bulk_clear", _, socket),
    do:
      assign(socket, search_bulk: %{empty() | operations: socket.assigns.search_bulk.operations})

  def event(_, _, socket), do: socket

  defp send_batch(socket, access, command) do
    state = socket.assigns.search_bulk

    case Loom.bulk_select(access.instance, access.context, command) do
      {:ok, view} ->
        assign(socket, search_bulk: %{state | command: command, result: view, notice: nil})

      {:error, %{code: code}} ->
        assign(socket, search_bulk: %{state | command: command, notice: Actions.error(code)})
    end
  end

  defp current_access(socket) do
    with {:ok, access} <- Access.resolve(socket),
         true <- not is_nil(socket.assigns.access),
         true <- Actions.identity(access) == Actions.identity(socket.assigns.access) do
      {:ok, access}
    else
      _ -> {:error, %{code: :forbidden}}
    end
  end

  defp notice(socket, message),
    do: assign(socket, search_bulk: %{socket.assigns.search_bulk | notice: message})

  attr(:state, :map, required: true)

  def panel(assigns) do
    ~H"""
    <section
      :if={@state.operations != []}
      id="search-bulk"
      class="loom-search-bulk"
      aria-label="Act on matching runs"
    >
      <div :if={is_nil(@state.preview)} class="loom-action-buttons">
        <button
          :for={operation <- @state.operations}
          type="button"
          class="loom-button"
          id={"search-bulk-#{operation}"}
          phx-click="search_bulk_preview"
          phx-value-operation={operation}
        >
          {label(operation)} all matching
        </button>
      </div>
      <div :if={@state.preview && is_nil(@state.result)} id="search-bulk-preview" class="loom-panel">
        <h2>{label(@state.operation)} all matching — confirm</h2>
        <p>
          {@state.preview.matched} runs match these filters; {@state.preview.eligible} can be {past(
            @state.operation
          )}. This batch takes the newest {@state.preview.selected} (at most {@state.preview.limit}); runs that match later are not added.
        </p>
        <ul :if={@state.preview.sample != []} id="search-bulk-sample" class="loom-muted">
          <li :for={run <- @state.preview.sample}>{run.name} · {run.workflow_id} · {run.status}</li>
        </ul>
        <form id="search-bulk-confirm" phx-submit="search_bulk_confirm">
          <label for="search-bulk-reason">Reason</label>
          <textarea
            id="search-bulk-reason"
            name="search_bulk[reason]"
            required
            maxlength="4096"
            rows="2"
          ></textarea>
          <div class="loom-action-buttons">
            <button type="button" class="loom-button" phx-click="search_bulk_clear">Go back</button>
            <button
              type="submit"
              class="loom-button loom-button-primary"
              disabled={@state.preview.selected == 0}
            >
              {label(@state.operation)} {@state.preview.selected} runs
            </button>
          </div>
        </form>
      </div>
      <div :if={@state.result} id="search-bulk-result" class="loom-panel">
        <h2>{label(@state.operation)}: {@state.result.status}</h2>
        <p>
          {@state.result.counts.accepted} accepted, {@state.result.counts.rejected} refused, {@state.result.counts.pending} pending.
        </p>
        <div class="loom-action-buttons">
          <button
            :if={@state.result.status == :pending}
            type="button"
            class="loom-button"
            phx-click="search_bulk_continue"
          >
            Continue the batch
          </button>
          <button type="button" class="loom-button" phx-click="search_bulk_clear">Done</button>
        </div>
      </div>
      <p :if={@state.notice} class="loom-action-notice" role="alert">{@state.notice}</p>
    </section>
    """
  end

  defp label(:cancel), do: "Cancel"
  defp label(:pause), do: "Pause"
  defp label(:unpause), do: "Unpause"
  defp past(:cancel), do: "cancelled"
  defp past(:pause), do: "paused"
  defp past(:unpause), do: "unpaused"
end
