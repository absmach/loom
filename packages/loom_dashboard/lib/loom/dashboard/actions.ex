defmodule Loom.Dashboard.Actions do
  @moduledoc false

  def available(resolver, access, run, selected) do
    legal =
      if selected && selected.status == :waiting_gate,
        do: [:approve, :reject, :cancel],
        else: [:cancel]

    if run.status in [:running, :waiting_for_approval],
      do: Enum.filter(legal, &(&1 in permissions(resolver, access, run))),
      else: []
  end

  def permissions(resolver, access, run) do
    if function_exported?(resolver, :actions, 2) and
         function_exported?(resolver, :authorize_action, 3) do
      offered = resolver.actions(access, run)

      if is_list(offered),
        do: Enum.filter([:approve, :reject, :cancel], &(&1 in offered)),
        else: []
    else
      []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  def identity(access), do: {access.instance, access.context}

  def begin(action, run, selected, access) do
    id = "dashboard-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

    command =
      case action do
        :cancel ->
          {:ok, Loom.Workflow.cancellation(run, id, "Operator cancellation")}

        decision when decision in [:approve, :reject] ->
          with {:ok, command} <-
                 Loom.Workflow.decision(run, selected.id, id, decision, "pending-host-receipt") do
            {:ok, Map.delete(command, :receipt_ref)}
          end
      end

    with {:ok, command} <- command do
      {:ok,
       %{
         action: action,
         command: command,
         prepared: nil,
         binding: identity(access),
         step_id: selected.id,
         run_name: run.name
       }}
    end
  end

  # Only the reason is accepted from the form. Actor, scope, target, revision,
  # candidate, evidence and command ID come from the server's reviewed snapshot.
  def prepare(resolver, access, %{prepared: nil} = pending, reason) do
    with {:ok, command} <- reason(pending, reason) do
      case {pending.action, resolver.authorize_action(pending.action, access, command)} do
        {:cancel, :ok} ->
          {:ok, command}

        {decision, {:ok, receipt}}
        when decision in [:approve, :reject] and is_binary(receipt) and
               byte_size(receipt) in 1..256 ->
          {:ok, Map.put(command, :receipt_ref, receipt)}

        _ ->
          {:error, %{code: :forbidden}}
      end
    end
  rescue
    _ -> {:error, %{code: :forbidden}}
  catch
    _, _ -> {:error, %{code: :forbidden}}
  end

  def prepare(_, _, %{prepared: command}, _), do: {:ok, command}

  defp reason(%{action: :cancel, command: command}, reason) when is_binary(reason) do
    reason = String.trim(reason)

    if String.valid?(reason) and byte_size(reason) in 1..4096,
      do: {:ok, %{command | reason: reason}},
      else: {:error, %{code: :invalid_reason}}
  end

  defp reason(%{action: :cancel}, _), do: {:error, %{code: :invalid_reason}}
  defp reason(%{command: command}, _), do: {:ok, command}

  def dispatch(access, :cancel, command),
    do: Loom.cancel(access.instance, access.context, command)

  def dispatch(access, _, command), do: Loom.decide_gate(access.instance, access.context, command)

  def error(:invalid_reason), do: "Enter a cancellation reason (1–4096 bytes)."
  def error(:forbidden), do: "You are not authorized to perform this action."

  def error(:unavailable),
    do: "The outcome could not be confirmed. Retry uses the same command ID."

  def error(code)
      when code in [:stale_revision, :stale_gate, :gate_not_waiting, :workflow_not_active],
      do: "This run changed. Review its current state and choose the action again."

  def error(_), do: "The action was not accepted. Review the run before trying again."
end
