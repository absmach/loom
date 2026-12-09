# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Budget do
  @moduledoc false
  use Phoenix.Component
  import Phoenix.LiveView, only: [start_async: 3, cancel_async: 2, push_patch: 2]
  alias Loom.Dashboard.{Access, Actions, Live}

  def empty do
    %{
      enabled: false,
      snapshot: nil,
      draft: nil,
      fields: %{mode: "finite", budget_microunits: "", reason: ""},
      command: nil,
      receipt: nil,
      confirmed: false,
      busy: false,
      uncertain: false,
      notice: nil
    }
  end

  def enabled?(resolver, access) do
    function_exported?(resolver, :budget_actions, 1) and
      function_exported?(resolver, :authorize_action, 3) and
      case resolver.budget_actions(access) do
        actions when is_list(actions) -> :set_budget in actions
        _ -> false
      end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def reset(socket) do
    socket =
      if socket.assigns.budget.busy,
        do: cancel_async(socket, {:budget, socket.assigns.budget.command.command_id}),
        else: socket

    assign(socket, budget: empty())
  end

  # Refresh and URL recovery only observe; neither can submit a command.
  def load(socket, access) do
    enabled = enabled?(socket.assigns.resolver, access)
    id = socket.assigns.params["budget"]

    if enabled or id not in [nil, ""] do
      case Loom.budget(access.instance, access.context) do
        {:ok, snapshot} ->
          socket =
            if socket.assigns.budget.draft &&
                 socket.assigns.budget.draft.instance_id != snapshot.instance_id,
               do: reset(socket),
               else: socket

          state = socket.assigns.budget
          state = if not enabled and not state.confirmed, do: empty(), else: state
          state = %{state | enabled: enabled, snapshot: snapshot}

          case load_receipt(state, access, id) do
            {:error, code} ->
              socket |> reset() |> assign(budget: %{empty() | notice: error(code)})

            loaded ->
              assign(socket, budget: loaded)
          end

        {:error, %{code: code}} ->
          socket = reset(socket)
          assign(socket, budget: %{empty() | notice: error(code)})
      end
    else
      reset(socket)
    end
  end

  defp load_receipt(state, _access, id) when id in [nil, ""], do: state

  defp load_receipt(state, access, id) do
    case Loom.budget_result(access.instance, access.context, id) do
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
                    "Receipt not available. Refresh to check for a saved result. Opening this link does not change the budget."
                )
        }

      {:error, %{code: code}} ->
        {:error, code}
    end
  end

  def event("budget_edit", %{"revision" => revision}, socket) do
    state = socket.assigns.budget

    with true <- not state.busy and is_nil(state.draft) and is_nil(state.command),
         true <- socket.assigns.params["budget"] in [nil, ""],
         {:ok, access} <- current_access(socket),
         true <- enabled?(socket.assigns.resolver, access),
         {:ok, snapshot} <- Loom.budget(access.instance, access.context),
         true <- to_string(snapshot.revision) == revision do
      assign(socket,
        budget: %{
          state
          | draft: snapshot,
            snapshot: snapshot,
            fields: %{
              mode: if(snapshot.budget_microunits == :null, do: "disabled", else: "finite"),
              budget_microunits:
                if(snapshot.budget_microunits == :null,
                  do: "",
                  else: to_string(snapshot.budget_microunits)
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
          "Instance budget changed or access is no longer available. Refresh and review the current limit."
        )
    end
  end

  def event(
        "budget_change",
        %{"budget" => %{"mode" => mode, "budget_microunits" => limit, "reason" => reason}},
        socket
      )
      when mode in ["finite", "disabled"] and is_binary(limit) and byte_size(limit) <= 16 and
             is_binary(reason) and
             byte_size(reason) <= 4096 do
    state = socket.assigns.budget

    if state.draft && !state.command && String.valid?(reason),
      do:
        assign(socket,
          budget: %{
            state
            | fields: %{mode: mode, budget_microunits: limit, reason: reason},
              notice: nil
          }
        ),
      else: socket
  end

  def event(
        "budget_preview",
        %{"budget" => %{"mode" => mode, "budget_microunits" => limit, "reason" => reason}},
        socket
      )
      when is_binary(limit) and is_binary(reason) do
    state = socket.assigns.budget
    reason = String.trim(reason)

    with true <- is_map(state.draft) and is_nil(state.command) and not state.busy,
         {:ok, access} <- current_access(socket),
         true <- enabled?(socket.assigns.resolver, access),
         {:ok, _} <- Loom.budget(access.instance, access.context),
         {:ok, ceiling} <- parse_limit(mode, limit),
         true <- String.valid?(reason) and byte_size(reason) in 1..4096 do
      id =
        "dashboard-budget-" <>
          Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

      command = Loom.Budget.change(state.draft, id, ceiling, reason)
      assign(socket, budget: %{state | command: command, notice: nil})
    else
      _ ->
        notice(
          socket,
          "Choose a finite limit from 0 to 9007199254740991 or Disabled, and enter a reason (up to 4096 bytes). Current budget access is required."
        )
    end
  end

  def event("budget_confirm", _, socket) do
    state = socket.assigns.budget

    if is_map(state.command) and not state.confirmed and not state.busy,
      do: dispatch(socket, state.command),
      else: socket
  end

  def event("budget_retry", _, socket) do
    state = socket.assigns.budget

    if state.uncertain and not state.busy and is_map(state.command) and is_nil(state.receipt),
      do: dispatch(socket, state.command),
      else: socket
  end

  def event("budget_clear", _, socket) do
    if socket.assigns.budget.busy do
      socket
    else
      socket
      |> reset()
      |> push_patch(
        to:
          Live.path(
            socket.assigns.base_path,
            Map.drop(socket.assigns.params, ["budget", "id"])
          )
      )
    end
  end

  def event(_, _, socket), do: socket

  defp dispatch(socket, command) do
    instance_id = socket.assigns.budget.draft.instance_id

    with {:ok, access} <- current_access(socket),
         :ok <- authorize(socket.assigns.resolver, access, command, instance_id) do
      resolver = socket.assigns.resolver
      session = socket.assigns.host_session
      workspace = socket.assigns.params["workspace"]
      binding = Actions.identity(access)

      state = %{
        socket.assigns.budget
        | busy: true,
          confirmed: true,
          uncertain: false,
          notice: nil
      }

      params =
        Map.put(socket.assigns.params, "budget", command.command_id) |> Map.delete("id")

      socket
      |> assign(budget: state)
      |> push_patch(to: Live.path(socket.assigns.base_path, params))
      |> start_async({:budget, command.command_id}, fn ->
        with {_, {:ok, fresh}} <- Access.load(resolver, session, workspace),
             true <- Actions.identity(fresh) == binding,
             :ok <- authorize(resolver, fresh, command, instance_id) do
          Loom.set_budget(fresh.instance, fresh.context, command)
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
           Loom.budget(access.instance, access.context),
         :ok <- resolver.authorize_action(:set_budget, access, command) do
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
    state = socket.assigns.budget

    if state.command && state.command.command_id == id do
      {message, uncertain} =
        case outcome do
          {:ok, {:ok, _}} -> {nil, false}
          {:ok, {:error, %{code: code}}} -> {error(code), code == :unavailable}
          _ -> {error(:unavailable), true}
        end

      socket =
        assign(socket, budget: %{state | busy: false, notice: message, uncertain: uncertain})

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
    do: assign(socket, budget: %{socket.assigns.budget | notice: message})

  defp error(:stale_revision),
    do:
      "Instance budget changed after this preview. Close this request and review the current limit before making a new change."

  defp error(:forbidden), do: "Instance budget access is no longer authorized."

  defp error(:unavailable),
    do:
      "The result is uncertain. Refresh to check the saved receipt, or explicitly retry this same request."

  defp error(_),
    do: "This budget request could not be accepted. Close it and review the current limit."

  defp parse_limit("disabled", _), do: {:ok, :null}

  defp parse_limit("finite", limit) do
    case Integer.parse(limit) do
      {n, ""} when n in 0..9_007_199_254_740_991 -> {:ok, n}
      _ -> :error
    end
  end

  defp parse_limit(_, _), do: :error
  defp limit_label(:null), do: "Disabled"
  defp limit_label(n), do: to_string(n)
  defp limit_value(:null), do: "disabled"
  defp limit_value(n), do: to_string(n)
  defp status(:null), do: "Budget checks disabled"
  defp status(n), do: "#{n} microunits cumulative budget"

  attr(:state, :map, required: true)
  attr(:receipt_id, :string, default: "")

  def panel(assigns) do
    ~H"""
    <section
      :if={@state.snapshot || @state.notice}
      id="budget-control"
      class="loom-panel loom-capacity"
      aria-labelledby="budget-title"
    >
      <header>
        <div>
          <h2 id="budget-title">Instance operation budget</h2><p class="loom-muted">
            Cumulative budget in microunits, shared by every workspace and tenant in this instance.
          </p>
        </div>
        <button
          :if={
            @state.enabled && @state.snapshot && !@state.draft && !@state.command &&
              @receipt_id in [nil, ""]
          }
          id="budget-edit"
          class="loom-button"
          phx-click="budget_edit"
          phx-value-revision={@state.snapshot.revision}
        >Change budget</button>
      </header>
      <div
        :if={@state.snapshot}
        id="budget-current"
        data-limit={limit_value(@state.snapshot.budget_microunits)}
        data-revision={@state.snapshot.revision}
      >
        <strong>{status(@state.snapshot.budget_microunits)}</strong>
        <p class="loom-muted">
          Instance <code>{@state.snapshot.instance_id}</code>
          · Current revision {@state.snapshot.revision}
        </p>
      </div>
      <p>
        Charges and held reservations count toward this budget. Changing it never resets usage or cancels already admitted work.
      </p>
      <p :if={@state.notice} id="budget-notice" role="status">{@state.notice}</p>
      <form
        :if={@state.draft && !@state.command}
        id="budget-form"
        phx-change="budget_change"
        phx-submit="budget_preview"
        phx-auto-recover="ignore"
      >
        <label for="budget-mode">Budget checks<select
          id="budget-mode"
          name="budget[mode]"
        >
          <option value="finite" selected={@state.fields.mode == "finite"}>Finite budget</option>
          <option value="disabled" selected={@state.fields.mode == "disabled"}>Disabled</option>
        </select></label>
        <label for="budget-limit" hidden={@state.fields.mode == "disabled"}>Cumulative budget (microunits)<input
          id="budget-limit"
          name="budget[budget_microunits]"
          type="number"
          min="0"
          max="9007199254740991"
          step="1"
          value={@state.fields.budget_microunits}
          required={@state.fields.mode == "finite"}
          readonly={@state.fields.mode == "disabled"}
        /></label>
        <p :if={@state.fields.mode == "disabled"} class="loom-muted">
          Disabled skips instance and workflow budget checks and creates no budget reservations for new operations. Existing charges and reservations remain recorded.
        </p>
        <label for="budget-reason">Reason<textarea
          id="budget-reason"
          name="budget[reason]"
          maxlength="4096"
          required
        >{@state.fields.reason}</textarea></label>
        <div class="loom-action-buttons">
          <button type="button" class="loom-button" phx-click="budget_clear">Cancel</button><button
            id="budget-preview"
            type="submit"
            class="loom-button"
          >Review budget change</button>
        </div>
      </form>
      <div :if={@state.command && !@state.confirmed} id="budget-preview-panel">
        <h3>Confirm instance-wide budget change</h3>
        <dl>
          <dt>Instance</dt><dd>{@state.draft.instance_id}</dd><dt>Expected revision</dt><dd>
            {@state.command.expected_revision}
          </dd>
          <dt>Budget (microunits)</dt><dd>
            {limit_label(@state.draft.budget_microunits)} → {limit_label(
              @state.command.budget_microunits
            )}
          </dd><dt>Reason</dt><dd>{@state.command.reason}</dd>
        </dl>
        <p :if={@state.command.budget_microunits == 0}>
          Zero can admit free operations only when existing charges and reservations are also zero. To stop all new operation admissions, use the admission limit instead.
        </p>
        <p :if={@state.command.budget_microunits != :null}>
          New operations must fit within the instance and workflow budgets. Existing charges and held reservations count; lowering the ceiling can deny new operations without calling their adapter.
        </p>
        <p :if={@state.command.budget_microunits == :null}>
          Disabled skips both instance and workflow budget checks. New operations receive no budget reservations. Existing charges and held reservations remain recorded, and previously budgeted work can still settle usage.
        </p>
        <p :if={
          @state.draft.budget_microunits == :null != (@state.command.budget_microunits == :null)
        }>
          Changing the accounting mode prevents explicit continuation of existing workflows until their original mode is restored. Enabling checks can refuse admission if earlier work has unknown accounting history.
        </p>
        <p>
          Changing the budget does not retry denied work, resume suspended workflows or raise workflow budget limits. Worker capacity, admission limits and deadlines still apply.
        </p>
        <div class="loom-action-buttons">
          <button class="loom-button" phx-click="budget_clear">Cancel</button><button
            id="budget-confirm"
            class="loom-button"
            phx-click="budget_confirm"
          >Confirm budget change</button>
        </div>
      </div>
      <p :if={@state.busy} id="budget-progress" role="status">Applying budget change…</p>
      <div
        :if={@state.receipt}
        id="budget-receipt"
        data-limit={limit_value(@state.receipt.budget_microunits)}
        data-revision={@state.receipt.revision}
      >
        <h3>Saved budget receipt</h3><p class="loom-muted">
          This records an accepted change. The current limit is shown above.
        </p>
        <dl>
          <dt>Request</dt><dd>{@state.receipt.command_id}</dd><dt>Instance</dt><dd>
            {@state.receipt.instance_id}
          </dd>
          <dt>Revision</dt><dd>{@state.receipt.expected_revision} → {@state.receipt.revision}</dd><dt>
            Budget (microunits)
          </dt><dd>
            {limit_label(@state.receipt.previous_budget_microunits)} → {limit_label(
              @state.receipt.budget_microunits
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
          id="budget-retry"
          class="loom-button"
          phx-click="budget_retry"
        >Retry this request</button>
        <button id="budget-close" class="loom-button" phx-click="budget_clear">Close request</button>
      </div>
    </section>
    """
  end
end
