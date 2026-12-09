# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.OutstandingCapacity do
  @moduledoc false
  use Phoenix.Component
  import Phoenix.LiveView, only: [start_async: 3, cancel_async: 2, push_patch: 2]
  alias Loom.Dashboard.{Access, Actions, Resources}

  def empty do
    %{
      enabled: false,
      snapshot: nil,
      draft: nil,
      fields: %{mode: "finite", max_outstanding: "", reason: ""},
      command: nil,
      receipt: nil,
      confirmed: false,
      busy: false,
      uncertain: false,
      notice: nil
    }
  end

  def enabled?(resolver, access) do
    function_exported?(resolver, :outstanding_capacity_actions, 1) and
      function_exported?(resolver, :authorize_action, 3) and
      case resolver.outstanding_capacity_actions(access) do
        actions when is_list(actions) -> :set_outstanding_capacity in actions
        _ -> false
      end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def reset(socket) do
    socket =
      if socket.assigns.outstanding.busy,
        do: cancel_async(socket, {:outstanding, socket.assigns.outstanding.command.command_id}),
        else: socket

    assign(socket, outstanding: empty())
  end

  # Refresh and URL recovery only observe; neither can submit a command.
  def load(socket, access) do
    enabled = enabled?(socket.assigns.resolver, access)
    id = socket.assigns.params["outstanding"]

    if enabled or id not in [nil, ""] do
      case Loom.outstanding_capacity(access.instance, access.context) do
        {:ok, snapshot} ->
          socket =
            if socket.assigns.outstanding.draft &&
                 socket.assigns.outstanding.draft.instance_id != snapshot.instance_id,
               do: reset(socket),
               else: socket

          state = socket.assigns.outstanding
          state = if not enabled and not state.confirmed, do: empty(), else: state
          state = %{state | enabled: enabled, snapshot: snapshot}

          case load_receipt(state, access, id) do
            {:error, code} ->
              socket |> reset() |> assign(outstanding: %{empty() | notice: error(code)})

            loaded ->
              assign(socket, outstanding: loaded)
          end

        {:error, %{code: code}} ->
          socket = reset(socket)
          assign(socket, outstanding: %{empty() | notice: error(code)})
      end
    else
      reset(socket)
    end
  end

  defp load_receipt(state, _access, id) when id in [nil, ""], do: state

  defp load_receipt(state, access, id) do
    case Loom.outstanding_capacity_result(access.instance, access.context, id) do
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
                    "Receipt not available. Refresh to check for a saved result. Opening this link does not change admission."
                )
        }

      {:error, %{code: code}} ->
        {:error, code}
    end
  end

  def event("outstanding_edit", %{"revision" => revision}, socket) do
    state = socket.assigns.outstanding

    with true <- not state.busy and is_nil(state.draft) and is_nil(state.command),
         true <- socket.assigns.params["outstanding"] in [nil, ""],
         {:ok, access} <- current_access(socket),
         true <- enabled?(socket.assigns.resolver, access),
         {:ok, snapshot} <- Loom.outstanding_capacity(access.instance, access.context),
         true <- to_string(snapshot.revision) == revision do
      assign(socket,
        outstanding: %{
          state
          | draft: snapshot,
            snapshot: snapshot,
            fields: %{
              mode: if(snapshot.max_outstanding == :null, do: "unlimited", else: "finite"),
              max_outstanding:
                if(snapshot.max_outstanding == :null,
                  do: "",
                  else: to_string(snapshot.max_outstanding)
                ),
              reason: ""
            },
            notice: nil
        }
      )
    else
      _ ->
        notice(
          socket,
          "Admission capacity changed or access is no longer available. Refresh and review the current limit."
        )
    end
  end

  def event(
        "outstanding_change",
        %{"outstanding" => %{"mode" => mode, "max_outstanding" => limit, "reason" => reason}},
        socket
      )
      when mode in ["finite", "unlimited"] and is_binary(limit) and byte_size(limit) <= 16 and
             is_binary(reason) and
             byte_size(reason) <= 4096 do
    state = socket.assigns.outstanding

    if state.draft && !state.command && String.valid?(reason),
      do:
        assign(socket,
          outstanding: %{
            state
            | fields: %{mode: mode, max_outstanding: limit, reason: reason},
              notice: nil
          }
        ),
      else: socket
  end

  def event(
        "outstanding_preview",
        %{"outstanding" => %{"mode" => mode, "max_outstanding" => limit, "reason" => reason}},
        socket
      )
      when is_binary(limit) and is_binary(reason) do
    state = socket.assigns.outstanding
    reason = String.trim(reason)

    with true <- is_map(state.draft) and is_nil(state.command) and not state.busy,
         {:ok, access} <- current_access(socket),
         true <- enabled?(socket.assigns.resolver, access),
         {:ok, _} <- Loom.outstanding_capacity(access.instance, access.context),
         {:ok, ceiling} <- parse_limit(mode, limit),
         true <- String.valid?(reason) and byte_size(reason) in 1..4096 do
      id =
        "dashboard-outstanding-" <>
          Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

      command = Loom.Capacity.outstanding_change(state.draft, id, ceiling, reason)
      assign(socket, outstanding: %{state | command: command, notice: nil})
    else
      _ ->
        notice(
          socket,
          "Choose a finite limit from 0 to 1000000 or Unlimited, and enter a reason (up to 4096 bytes). Current admission access is required."
        )
    end
  end

  def event("outstanding_confirm", _, socket) do
    state = socket.assigns.outstanding

    if is_map(state.command) and not state.confirmed and not state.busy,
      do: dispatch(socket, state.command),
      else: socket
  end

  def event("outstanding_retry", _, socket) do
    state = socket.assigns.outstanding

    if state.uncertain and not state.busy and is_map(state.command) and is_nil(state.receipt),
      do: dispatch(socket, state.command),
      else: socket
  end

  def event("outstanding_clear", _, socket) do
    if socket.assigns.outstanding.busy do
      socket
    else
      socket
      |> reset()
      |> push_patch(
        to:
          Resources.execution_path(
            socket.assigns.base_path,
            Map.drop(socket.assigns.params, ["outstanding", "id"])
          )
      )
    end
  end

  def event(_, _, socket), do: socket

  defp dispatch(socket, command) do
    instance_id = socket.assigns.outstanding.draft.instance_id

    with {:ok, access} <- current_access(socket),
         :ok <- authorize(socket.assigns.resolver, access, command, instance_id) do
      resolver = socket.assigns.resolver
      session = socket.assigns.host_session
      workspace = socket.assigns.params["workspace"]
      binding = Actions.identity(access)

      state = %{
        socket.assigns.outstanding
        | busy: true,
          confirmed: true,
          uncertain: false,
          notice: nil
      }

      params =
        Map.put(socket.assigns.params, "outstanding", command.command_id) |> Map.delete("id")

      socket
      |> assign(outstanding: state)
      |> push_patch(to: Resources.execution_path(socket.assigns.base_path, params))
      |> start_async({:outstanding, command.command_id}, fn ->
        with {_, {:ok, fresh}} <- Access.load(resolver, session, workspace),
             true <- Actions.identity(fresh) == binding,
             :ok <- authorize(resolver, fresh, command, instance_id) do
          Loom.set_outstanding_capacity(fresh.instance, fresh.context, command)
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
         {:ok, %{instance_id: ^instance_id}} <-
           Loom.outstanding_capacity(access.instance, access.context),
         :ok <- resolver.authorize_action(:set_outstanding_capacity, access, command) do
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
    state = socket.assigns.outstanding

    if state.command && state.command.command_id == id do
      {message, uncertain} =
        case outcome do
          {:ok, {:ok, _}} -> {nil, false}
          {:ok, {:error, %{code: code}}} -> {error(code), code == :unavailable}
          _ -> {error(:unavailable), true}
        end

      socket =
        assign(socket, outstanding: %{state | busy: false, notice: message, uncertain: uncertain})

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
    do: assign(socket, outstanding: %{socket.assigns.outstanding | notice: message})

  defp error(:stale_revision),
    do:
      "Admission capacity changed after this preview. Close this request and review the current limit before making a new change."

  defp error(:forbidden), do: "Admission capacity access is no longer authorized."

  defp error(:unavailable),
    do:
      "The result is uncertain. Refresh to check the saved receipt, or explicitly retry this same request."

  defp error(_),
    do: "This admission request could not be accepted. Close it and review the current limit."

  defp parse_limit("unlimited", _), do: {:ok, :null}

  defp parse_limit("finite", limit) do
    case Integer.parse(limit) do
      {n, ""} when n in 0..1_000_000 -> {:ok, n}
      _ -> :error
    end
  end

  defp parse_limit(_, _), do: :error
  defp limit_label(:null), do: "Unlimited"
  defp limit_label(n), do: to_string(n)
  defp limit_value(:null), do: "unlimited"
  defp limit_value(n), do: to_string(n)
  defp status(:null), do: "Unlimited outstanding operations"
  defp status(0), do: "New operation admissions closed"
  defp status(n), do: "#{n} outstanding operations maximum"

  attr(:state, :map, required: true)
  attr(:receipt_id, :string, default: "")

  attr(:observed, :any, default: nil)

  def panel(assigns) do
    ~H"""
    <section
      :if={@state.snapshot || @state.notice}
      id="outstanding-control"
      class="loom-panel loom-capacity"
      aria-labelledby="outstanding-title"
    >
      <header>
        <div>
          <h2 id="outstanding-title">Outstanding operations</h2><p class="loom-muted">
            Instance-wide admission ceiling
          </p>
        </div>
        <button
          :if={
            @state.enabled && @state.snapshot && !@state.draft && !@state.command &&
              @receipt_id in [nil, ""]
          }
          id="outstanding-edit"
          class="loom-button"
          phx-click="outstanding_edit"
          phx-value-revision={@state.snapshot.revision}
        >Change limit</button>
      </header>
      <div
        :if={@state.snapshot}
        id="outstanding-current"
        data-limit={limit_value(@state.snapshot.max_outstanding)}
        data-revision={@state.snapshot.revision}
      >
        <div class="loom-capacity-value">
          {if @state.snapshot.max_outstanding == :null, do: "∞", else: @state.snapshot.max_outstanding}<small>operation limit</small>
        </div>
        <p class="loom-capacity-observation">
          <span class="loom-dot status-waiting_for_approval"></span>{if is_integer(@observed),
            do: "#{@observed} held in selected runs",
            else: "Reservation count unavailable"}
        </p>
        <span class="loom-sr-only">{status(@state.snapshot.max_outstanding)}</span>
        <p class="loom-muted">
          Instance <code>{@state.snapshot.instance_id}</code>
          · Current revision {@state.snapshot.revision}
        </p>
      </div>
      <p>
        Reservations can outlive a local worker. A zero limit closes new admissions; admitted work continues.
      </p>
      <p :if={@state.notice} id="outstanding-notice" role="status">{@state.notice}</p>
      <form
        :if={@state.draft && !@state.command}
        id="outstanding-form"
        phx-change="outstanding_change"
        phx-submit="outstanding_preview"
        phx-auto-recover="ignore"
      >
        <label for="outstanding-mode">Admission limit<select
          id="outstanding-mode"
          name="outstanding[mode]"
        >
          <option value="finite" selected={@state.fields.mode == "finite"}>Finite limit</option>
          <option value="unlimited" selected={@state.fields.mode == "unlimited"}>Unlimited</option>
        </select></label>
        <label for="outstanding-limit" hidden={@state.fields.mode == "unlimited"}>Maximum outstanding operations<input
          id="outstanding-limit"
          name="outstanding[max_outstanding]"
          type="number"
          min="0"
          max="1000000"
          step="1"
          value={@state.fields.max_outstanding}
          required={@state.fields.mode == "finite"}
          readonly={@state.fields.mode == "unlimited"}
        /></label>
        <p :if={@state.fields.mode == "unlimited"} class="loom-muted">
          Unlimited removes this ceiling; other workflow limits and budgets still apply.
        </p>
        <label for="outstanding-reason">Reason<textarea
          id="outstanding-reason"
          name="outstanding[reason]"
          maxlength="4096"
          required
        >{@state.fields.reason}</textarea></label>
        <div class="loom-action-buttons">
          <button type="button" class="loom-button" phx-click="outstanding_clear">Cancel</button><button
            id="outstanding-preview"
            type="submit"
            class="loom-button"
          >Review admission change</button>
        </div>
      </form>
      <div :if={@state.command && !@state.confirmed} id="outstanding-preview-panel">
        <h3>Confirm instance-wide admission change</h3>
        <dl>
          <dt>Instance</dt><dd>{@state.draft.instance_id}</dd><dt>Expected revision</dt><dd>
            {@state.command.expected_revision}
          </dd>
          <dt>Outstanding limit</dt><dd>
            {limit_label(@state.draft.max_outstanding)} → {limit_label(@state.command.max_outstanding)}
          </dd><dt>Reason</dt><dd>{@state.command.reason}</dd>
        </dl>
        <p :if={@state.command.max_outstanding == 0}>
          Newly ready operations will fail admission without calling their adapter. Workflow submission stays open. Existing reservations and already admitted queued work remain intact.
        </p>
        <p :if={@state.command.max_outstanding != 0}>
          New operations can be admitted within the reviewed limit and existing rules. Lowering a limit below held reservations blocks further admissions until enough reservations are released.
        </p>
        <p>
          Changing this limit does not retry denied work or resume suspended workflows. Local worker slots, deadlines and budgets keep their existing rules.
        </p>
        <div class="loom-action-buttons">
          <button class="loom-button" phx-click="outstanding_clear">Cancel</button><button
            id="outstanding-confirm"
            class="loom-button"
            phx-click="outstanding_confirm"
          >Confirm admission change</button>
        </div>
      </div>
      <p :if={@state.busy} id="outstanding-progress" role="status">Applying admission change…</p>
      <div
        :if={@state.receipt}
        id="outstanding-receipt"
        data-limit={limit_value(@state.receipt.max_outstanding)}
        data-revision={@state.receipt.revision}
      >
        <h3>Saved admission receipt</h3><p class="loom-muted">
          This records an accepted change. The current limit is shown above.
        </p>
        <dl>
          <dt>Request</dt><dd>{@state.receipt.command_id}</dd><dt>Instance</dt><dd>
            {@state.receipt.instance_id}
          </dd>
          <dt>Revision</dt><dd>{@state.receipt.expected_revision} → {@state.receipt.revision}</dd><dt>
            Outstanding limit
          </dt><dd>
            {limit_label(@state.receipt.previous_max_outstanding)} → {limit_label(
              @state.receipt.max_outstanding
            )}
          </dd><dt>Reason</dt><dd>{@state.receipt.reason}</dd>
        </dl>
      </div>
      <div
        :if={!@state.busy && (@state.confirmed || @receipt_id not in [nil, ""])}
        class="loom-action-buttons"
      >
        <button
          :if={@state.enabled && @state.uncertain && @state.command && !@state.receipt}
          id="outstanding-retry"
          class="loom-button"
          phx-click="outstanding_retry"
        >Retry this request</button>
        <button id="outstanding-close" class="loom-button" phx-click="outstanding_clear">Close request</button>
      </div>
    </section>
    """
  end
end
