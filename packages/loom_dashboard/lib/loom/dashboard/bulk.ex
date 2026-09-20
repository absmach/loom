defmodule Loom.Dashboard.Bulk do
  @moduledoc false
  import Phoenix.Component, only: [assign: 2]
  import Phoenix.LiveView, only: [start_async: 3, cancel_async: 2, push_patch: 2]
  alias Loom.Dashboard.{Access, Actions, Live}

  def empty do
    %{selection: %{}, command: nil, confirmed: false, result: nil, busy: false, notice: nil}
  end

  def enabled?(resolver, access) do
    function_exported?(resolver, :bulk_actions, 1) and
      function_exported?(resolver, :authorize_action, 3) and
      :cancel in resolver.bulk_actions(access)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def eligible?(resolver, access, run) do
    run.status in [:running, :waiting_for_approval] and
      :cancel in Actions.permissions(resolver, access, run)
  end

  def reset(socket) do
    socket =
      if socket.assigns.bulk.busy,
        do: cancel_async(socket, {:bulk, socket.assigns.bulk.command.command_id}),
        else: socket

    assign(socket, bulk: empty(), bulk_enabled: false, bulk_selectable: [])
  end

  # Read-only on refresh/reconnect. URL identity can only select a native receipt;
  # it never supplies a command, target set, scope or authority.
  def load(socket, access) do
    resolver = socket.assigns.resolver
    enabled = enabled?(resolver, access)
    bulk = socket.assigns.bulk

    bulk =
      if not bulk.confirmed and
           (not enabled or not readable_selection?(resolver, access, bulk.selection)),
         do: empty(),
         else: bulk

    bulk =
      case socket.assigns.params["batch"] do
        id when is_binary(id) and id != "" ->
          case Loom.bulk_result(access.instance, access.context, id) do
            {:ok, %{operation: :cancel} = result} ->
              command = %{
                schema_version: 1,
                command_id: result.command_id,
                reason: result.reason,
                targets:
                  Enum.map(result.results, &Map.take(&1, [:workflow_id, :expected_revision]))
              }

              %{
                bulk
                | selection: %{},
                  command: command,
                  confirmed: true,
                  result: result,
                  notice: nil
              }

            {:ok, _} ->
              %{empty() | notice: "This batch operation is not supported by this dashboard yet."}

            {:error, %{code: code}} ->
              # A caller may reconnect before the manifest commits. No read sends
              # work; a later refresh can recover it. Never keep stale outcomes.
              retained = if bulk.busy or code == :unavailable, do: bulk, else: empty()

              message =
                if bulk.busy and code == :not_found,
                  do: bulk.notice,
                  else: bulk.notice || result_error(code)

              %{retained | result: nil, notice: message}
          end

        _ ->
          bulk
      end

    selectable =
      if enabled,
        do:
          for(run <- socket.assigns.runs, eligible?(resolver, access, run), do: run.workflow_id),
        else: []

    assign(socket, bulk: bulk, bulk_enabled: enabled, bulk_selectable: selectable)
  end

  def event("bulk_toggle", %{"id" => id, "revision" => revision}, socket) do
    bulk = socket.assigns.bulk

    with true <- is_nil(bulk.command) and socket.assigns.params["batch"] in [nil, ""],
         {:ok, access} <- current_access(socket),
         true <- enabled?(socket.assigns.resolver, access),
         run when not is_nil(run) <- Enum.find(socket.assigns.runs, &(&1.workflow_id == id)),
         true <- to_string(run.revision) == revision,
         true <- eligible?(socket.assigns.resolver, access, run) do
      cond do
        Map.has_key?(bulk.selection, id) ->
          assign(socket, bulk: %{bulk | selection: Map.delete(bulk.selection, id), notice: nil})

        map_size(bulk.selection) < 20 ->
          selected = Map.take(run, [:workflow_id, :revision, :name])

          assign(socket,
            bulk: %{bulk | selection: Map.put(bulk.selection, id, selected), notice: nil}
          )

        true ->
          notice(socket, "Select at most 20 runs per batch.")
      end
    else
      _ -> notice(socket, "This selection is no longer available. Refresh and review the runs.")
    end
  end

  def event("bulk_preview", _, socket) do
    bulk = socket.assigns.bulk

    with true <- is_nil(bulk.command) and map_size(bulk.selection) in 1..20,
         {:ok, access} <- current_access(socket),
         true <- enabled?(socket.assigns.resolver, access),
         true <- readable_selection?(socket.assigns.resolver, access, bulk.selection) do
      id = "dashboard-bulk-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
      command = Loom.Workflow.bulk_cancellation(Map.values(bulk.selection), id, "")
      assign(socket, bulk: %{bulk | command: command, notice: nil})
    else
      _ -> notice(socket, "Select currently authorized runs before reviewing cancellation.")
    end
  end

  def event("bulk_confirm", %{"bulk" => %{"reason" => reason}}, socket)
      when is_binary(reason) do
    bulk = socket.assigns.bulk
    reason = String.trim(reason)

    cond do
      is_nil(bulk.command) or bulk.confirmed or bulk.busy ->
        socket

      not String.valid?(reason) or byte_size(reason) not in 1..4096 ->
        notice(socket, Actions.error(:invalid_reason))

      true ->
        dispatch(socket, %{bulk.command | reason: reason})
    end
  end

  def event("bulk_continue", _, socket) do
    bulk = socket.assigns.bulk

    if bulk.confirmed and not bulk.busy and is_map(bulk.command) and
         (is_nil(bulk.result) or bulk.result.status == :pending),
       do: dispatch(socket, bulk.command),
       else: socket
  end

  def event("bulk_clear", _, socket) do
    if socket.assigns.bulk.busy do
      socket
    else
      socket
      |> reset()
      |> push_patch(
        to: Live.path(socket.assigns.base_path, Map.drop(socket.assigns.params, ["batch", "id"]))
      )
    end
  end

  def event(_, _, socket), do: socket

  defp dispatch(socket, command) do
    with {:ok, access} <- current_access(socket),
         :ok <- authorize(socket.assigns.resolver, access, command) do
      resolver = socket.assigns.resolver
      session = socket.assigns.host_session
      workspace = socket.assigns.params["workspace"]
      binding = Actions.identity(access)

      bulk = %{
        socket.assigns.bulk
        | command: command,
          confirmed: true,
          busy: true,
          notice: nil,
          selection: %{}
      }

      params = Map.put(socket.assigns.params, "batch", command.command_id) |> Map.delete("id")

      socket
      |> assign(bulk: bulk)
      |> push_patch(to: Live.path(socket.assigns.base_path, params))
      |> start_async({:bulk, command.command_id}, fn ->
        # Do not capture the socket or rely solely on render-time permission.
        with {_, {:ok, fresh}} <- Access.load(resolver, session, workspace),
             true <- Actions.identity(fresh) == binding,
             :ok <- authorize(resolver, fresh, command) do
          Loom.bulk_cancel(fresh.instance, fresh.context, command)
        else
          _ -> {:error, %{code: :forbidden}}
        end
      end)
    else
      _ -> notice(socket, Actions.error(:forbidden))
    end
  end

  def finish(socket, id, outcome) do
    if socket.assigns.bulk.command && socket.assigns.bulk.command.command_id == id do
      message =
        case outcome do
          {:ok, {:ok, _}} -> nil
          {:ok, {:error, %{code: code}}} -> Actions.error(code)
          _ -> Actions.error(:unavailable)
        end

      socket = assign(socket, bulk: %{socket.assigns.bulk | busy: false, notice: message})

      case current_access(socket) do
        {:ok, access} -> load(socket, access)
        _ -> reset(socket)
      end
    else
      socket
    end
  end

  # The host authorizes the complete frozen batch; normal native cancellation
  # additionally checks each target's current authority and expected revision.
  def authorize(resolver, access, command) do
    with true <- enabled?(resolver, access),
         {:ok, targets} <- pending_targets(access, command),
         true <-
           Enum.all?(targets, fn target ->
             case Loom.get(access.instance, access.context, target.workflow_id) do
               {:ok, run} -> :cancel in Actions.permissions(resolver, access, run)
               _ -> false
             end
           end),
         :ok <- resolver.authorize_action(:bulk_cancel, access, command) do
      :ok
    else
      _ -> {:error, %{code: :forbidden}}
    end
  rescue
    _ -> {:error, %{code: :forbidden}}
  catch
    _, _ -> {:error, %{code: :forbidden}}
  end

  defp pending_targets(access, command) do
    case Loom.bulk_result(access.instance, access.context, command.command_id) do
      {:ok, %{operation: :cancel} = result} ->
        {:ok, Enum.reject(result.results, &(&1.status in [:accepted, :rejected]))}

      {:error, %{code: :not_found}} ->
        {:ok, command.targets}

      _ ->
        {:error, %{code: :forbidden}}
    end
  end

  defp readable_selection?(resolver, access, selection) do
    Enum.all?(selection, fn {id, _} ->
      case Loom.get(access.instance, access.context, id) do
        {:ok, run} -> :cancel in Actions.permissions(resolver, access, run)
        _ -> false
      end
    end)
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

  defp notice(socket, message), do: assign(socket, bulk: %{socket.assigns.bulk | notice: message})

  defp result_error(:not_found),
    do:
      "Batch not available. Refresh to check for a saved result. Reading this link does not send cancellations."

  defp result_error(code), do: Actions.error(code)
end
