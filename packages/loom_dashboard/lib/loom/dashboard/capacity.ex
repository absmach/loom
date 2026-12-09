# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Capacity do
  @moduledoc false
  use Phoenix.Component
  import Phoenix.LiveView, only: [start_async: 3, cancel_async: 2, push_patch: 2]
  alias Loom.Dashboard.{Access, Actions, Resources}

  def empty do
    %{
      enabled: false,
      snapshot: nil,
      draft: nil,
      fields: %{max_workers: "", reason: ""},
      command: nil,
      receipt: nil,
      confirmed: false,
      busy: false,
      uncertain: false,
      notice: nil
    }
  end

  def enabled?(resolver, access) do
    function_exported?(resolver, :capacity_actions, 1) and
      function_exported?(resolver, :authorize_action, 3) and
      case resolver.capacity_actions(access) do
        actions when is_list(actions) -> :set_capacity in actions
        _ -> false
      end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def reset(socket) do
    socket =
      if socket.assigns.capacity.busy,
        do: cancel_async(socket, {:capacity, socket.assigns.capacity.command.command_id}),
        else: socket

    assign(socket, capacity: empty())
  end

  # Refresh and URL recovery only observe; neither can submit a command.
  def load(socket, access) do
    enabled = enabled?(socket.assigns.resolver, access)
    id = socket.assigns.params["capacity"]

    if enabled or id not in [nil, ""] do
      case Loom.capacity(access.instance, access.context) do
        {:ok, snapshot} ->
          socket =
            if socket.assigns.capacity.draft &&
                 socket.assigns.capacity.draft.instance_id != snapshot.instance_id,
               do: reset(socket),
               else: socket

          state = socket.assigns.capacity
          state = if not enabled and not state.confirmed, do: empty(), else: state
          state = %{state | enabled: enabled, snapshot: snapshot}

          case load_receipt(state, access, id) do
            {:error, code} ->
              socket |> reset() |> assign(capacity: %{empty() | notice: error(code)})

            loaded ->
              assign(socket, capacity: loaded)
          end

        {:error, %{code: code}} ->
          socket = reset(socket)
          assign(socket, capacity: %{empty() | notice: error(code)})
      end
    else
      reset(socket)
    end
  end

  defp load_receipt(state, _access, id) when id in [nil, ""], do: state

  defp load_receipt(state, access, id) do
    case Loom.capacity_result(access.instance, access.context, id) do
      {:ok, receipt} ->
        %{state | receipt: receipt, draft: nil, confirmed: true, uncertain: false, notice: nil}

      {:error, %{code: :not_found}} ->
        %{
          state
          | receipt: nil,
            notice:
              state.notice ||
                if(state.busy,
                  do: nil,
                  else:
                    "Receipt not available. Refresh to check for a saved result. Opening this link does not change capacity."
                )
        }

      {:error, %{code: code}} ->
        {:error, code}
    end
  end

  def event("capacity_edit", %{"revision" => revision}, socket) do
    state = socket.assigns.capacity

    with true <- not state.busy and is_nil(state.draft) and is_nil(state.command),
         true <- socket.assigns.params["capacity"] in [nil, ""],
         {:ok, access} <- current_access(socket),
         true <- enabled?(socket.assigns.resolver, access),
         {:ok, snapshot} <- Loom.capacity(access.instance, access.context),
         true <- to_string(snapshot.revision) == revision do
      assign(socket,
        capacity: %{
          state
          | draft: snapshot,
            snapshot: snapshot,
            fields: %{max_workers: to_string(snapshot.max_workers), reason: ""},
            notice: nil
        }
      )
    else
      _ ->
        notice(
          socket,
          "Capacity changed or access is no longer available. Refresh and review the current limit."
        )
    end
  end

  def event(
        "capacity_change",
        %{"capacity" => %{"max_workers" => limit, "reason" => reason}},
        socket
      )
      when is_binary(limit) and byte_size(limit) <= 16 and is_binary(reason) and
             byte_size(reason) <= 4096 do
    state = socket.assigns.capacity

    if state.draft && !state.command && String.valid?(reason),
      do:
        assign(socket,
          capacity: %{state | fields: %{max_workers: limit, reason: reason}, notice: nil}
        ),
      else: socket
  end

  def event(
        "capacity_preview",
        %{"capacity" => %{"max_workers" => limit, "reason" => reason}},
        socket
      )
      when is_binary(limit) and is_binary(reason) do
    state = socket.assigns.capacity
    reason = String.trim(reason)

    with true <- is_map(state.draft) and is_nil(state.command) and not state.busy,
         {:ok, access} <- current_access(socket),
         true <- enabled?(socket.assigns.resolver, access),
         {:ok, _} <- Loom.capacity(access.instance, access.context),
         {workers, ""} when workers in 0..1024 <- Integer.parse(limit),
         true <- String.valid?(reason) and byte_size(reason) in 1..4096 do
      id =
        "dashboard-capacity-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

      command = Loom.Capacity.change(state.draft, id, workers, reason)
      assign(socket, capacity: %{state | command: command, notice: nil})
    else
      _ ->
        notice(
          socket,
          "Enter a whole number from 0 to 1024 and a reason (up to 4096 bytes). Current capacity access is required."
        )
    end
  end

  def event("capacity_confirm", _, socket) do
    state = socket.assigns.capacity

    if is_map(state.command) and not state.confirmed and not state.busy,
      do: dispatch(socket, state.command),
      else: socket
  end

  def event("capacity_retry", _, socket) do
    state = socket.assigns.capacity

    if state.uncertain and not state.busy and is_map(state.command) and is_nil(state.receipt),
      do: dispatch(socket, state.command),
      else: socket
  end

  def event("capacity_clear", _, socket) do
    if socket.assigns.capacity.busy do
      socket
    else
      socket
      |> reset()
      |> push_patch(
        to:
          Resources.execution_path(
            socket.assigns.base_path,
            Map.drop(socket.assigns.params, ["capacity", "id"])
          )
      )
    end
  end

  def event(_, _, socket), do: socket

  defp dispatch(socket, command) do
    instance_id = socket.assigns.capacity.draft.instance_id

    with {:ok, access} <- current_access(socket),
         :ok <- authorize(socket.assigns.resolver, access, command, instance_id) do
      resolver = socket.assigns.resolver
      session = socket.assigns.host_session
      workspace = socket.assigns.params["workspace"]
      binding = Actions.identity(access)

      state = %{
        socket.assigns.capacity
        | busy: true,
          confirmed: true,
          uncertain: false,
          notice: nil
      }

      params = Map.put(socket.assigns.params, "capacity", command.command_id) |> Map.delete("id")

      socket
      |> assign(capacity: state)
      |> push_patch(to: Resources.execution_path(socket.assigns.base_path, params))
      |> start_async({:capacity, command.command_id}, fn ->
        with {_, {:ok, fresh}} <- Access.load(resolver, session, workspace),
             true <- Actions.identity(fresh) == binding,
             :ok <- authorize(resolver, fresh, command, instance_id) do
          Loom.set_capacity(fresh.instance, fresh.context, command)
        else
          _ -> {:error, %{code: :forbidden}}
        end
      end)
    else
      _ -> notice(socket, error(:forbidden))
    end
  end

  defp authorize(resolver, access, command, instance_id) do
    with true <- enabled?(resolver, access),
         {:ok, %{instance_id: ^instance_id}} <- Loom.capacity(access.instance, access.context),
         :ok <- resolver.authorize_action(:set_capacity, access, command) do
      :ok
    else
      _ -> {:error, %{code: :forbidden}}
    end
  rescue
    _ -> {:error, %{code: :forbidden}}
  catch
    _, _ -> {:error, %{code: :forbidden}}
  end

  def finish(socket, id, outcome) do
    state = socket.assigns.capacity

    if state.command && state.command.command_id == id do
      {message, uncertain} =
        case outcome do
          {:ok, {:ok, _}} -> {nil, false}
          {:ok, {:error, %{code: code}}} -> {error(code), code == :unavailable}
          _ -> {error(:unavailable), true}
        end

      socket =
        assign(socket, capacity: %{state | busy: false, notice: message, uncertain: uncertain})

      case current_access(socket) do
        {:ok, access} -> load(socket, access)
        _ -> reset(socket)
      end
    else
      socket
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
    do: assign(socket, capacity: %{socket.assigns.capacity | notice: message})

  defp error(:stale_revision),
    do:
      "Capacity changed after this preview. Close this request and review the current limit before making a new change."

  defp error(:forbidden), do: "Capacity access is no longer authorized."

  defp error(:unavailable),
    do:
      "The result is uncertain. Refresh to check the saved receipt, or explicitly retry this same request."

  defp error(_),
    do: "This capacity request could not be accepted. Close it and review the current limit."

  attr(:state, :map, required: true)
  attr(:receipt_id, :string, default: "")

  attr(:observed, :any, default: nil)

  def panel(assigns) do
    ~H"""
    <section
      :if={@state.snapshot || @state.notice}
      id="capacity-control"
      class="loom-panel loom-capacity"
      aria-labelledby="capacity-title"
    >
      <header>
        <div>
          <h2 id="capacity-title">Local execution</h2><p class="loom-muted">
            Instance-wide worker ceiling
          </p>
        </div>
        <button
          :if={
            @state.enabled && @state.snapshot && !@state.draft && !@state.command &&
              @receipt_id in [nil, ""]
          }
          id="capacity-edit"
          class="loom-button"
          phx-click="capacity_edit"
          phx-value-revision={@state.snapshot.revision}
        >Change limit</button>
      </header>
      <div
        :if={@state.snapshot}
        id="capacity-current"
        data-limit={@state.snapshot.max_workers}
        data-revision={@state.snapshot.revision}
      >
        <div class="loom-capacity-value">
          {@state.snapshot.max_workers}<small>worker limit</small>
        </div>
        <p class="loom-capacity-observation">
          <span class="loom-dot status-running"></span>{if is_integer(@observed),
            do: "#{@observed} active in selected runs",
            else: "Active count unavailable"}
        </p>
        <p class="loom-muted">
          Instance <code>{@state.snapshot.instance_id}</code>
          · Current revision {@state.snapshot.revision}
        </p>
      </div>
      <p>
        New starts wait at the local ceiling. A zero limit pauses starts; active work continues.
      </p>
      <p :if={@state.notice} id="capacity-notice" role="status">{@state.notice}</p>
      <form
        :if={@state.draft && !@state.command}
        id="capacity-form"
        phx-change="capacity_change"
        phx-submit="capacity_preview"
        phx-auto-recover="ignore"
      >
        <label for="capacity-workers">Maximum local workers<input
          id="capacity-workers"
          name="capacity[max_workers]"
          type="number"
          min="0"
          max="1024"
          step="1"
          value={@state.fields.max_workers}
          required
        /></label>
        <label for="capacity-reason">Reason<textarea
          id="capacity-reason"
          name="capacity[reason]"
          maxlength="4096"
          required
        >{@state.fields.reason}</textarea></label>
        <div class="loom-action-buttons">
          <button type="button" class="loom-button" phx-click="capacity_clear">Cancel</button><button
            id="capacity-preview"
            type="submit"
            class="loom-button"
          >Review change</button>
        </div>
      </form>
      <div :if={@state.command && !@state.confirmed} id="capacity-preview-panel">
        <h3>Confirm instance-wide change</h3>
        <dl>
          <dt>Instance</dt><dd>{@state.draft.instance_id}</dd><dt>Expected revision</dt><dd>
            {@state.command.expected_revision}
          </dd><dt>Worker limit</dt><dd>{@state.draft.max_workers} → {@state.command.max_workers}</dd><dt>
            Reason
          </dt><dd>{@state.command.reason}</dd>
        </dl>
        <p :if={@state.command.max_workers == 0}>
          All new local worker starts in this instance will pause. Active work will continue.
        </p>
        <p :if={@state.command.max_workers > 0}>
          Eligible queued work may start up to this limit. Suspended workflows still require explicit continuation.
        </p>
        <div class="loom-action-buttons">
          <button class="loom-button" phx-click="capacity_clear">Cancel</button><button
            id="capacity-confirm"
            class="loom-button"
            phx-click="capacity_confirm"
          >Confirm capacity change</button>
        </div>
      </div>
      <p :if={@state.busy} id="capacity-progress" role="status">Applying capacity change…</p>
      <div
        :if={@state.receipt}
        id="capacity-receipt"
        data-limit={@state.receipt.max_workers}
        data-revision={@state.receipt.revision}
      >
        <h3>Saved change receipt</h3>
        <p class="loom-muted">This records an accepted change. The current limit is shown above.</p>
        <dl>
          <dt>Request</dt><dd>{@state.receipt.command_id}</dd><dt>Instance</dt><dd>
            {@state.receipt.instance_id}
          </dd><dt>Revision</dt><dd>
            {@state.receipt.expected_revision} → {@state.receipt.revision}
          </dd><dt>Worker limit</dt><dd>
            {@state.receipt.previous_max_workers} → {@state.receipt.max_workers}
          </dd><dt>Reason</dt><dd>{@state.receipt.reason}</dd>
        </dl>
      </div>
      <div
        :if={!@state.busy && (@state.confirmed || @receipt_id not in [nil, ""])}
        class="loom-action-buttons"
      >
        <button
          :if={@state.enabled && @state.uncertain && @state.command && !@state.receipt}
          id="capacity-retry"
          class="loom-button"
          phx-click="capacity_retry"
        >Retry this request</button>
        <button id="capacity-close" class="loom-button" phx-click="capacity_clear">Close request</button>
      </div>
    </section>
    """
  end
end
