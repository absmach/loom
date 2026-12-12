# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Lifecycle do
  @moduledoc false
  @actions ~w(status policy_get policy_set archive_prepare archive_prune archive_read archive_list retention_candidates import_open import_chunk import_preview import_activate history_correct history_list restore_status restore_begin restore_reconcile restore_open restore_preview restore_settle scope_status scope_retire scope_expire service_status service_configure archive_gc_preview archive_gc_prune retention_expire)a
  @fields ~w(command_id expected_revision workflow_id manifest_digest after_id limit min_age_ms max_workflows max_hot_workflows max_history_rows max_lifecycle_rows batch_id source unit_version expected_rows chunk_id rows digest call_id microunits tokens receipt_ref expected_epoch state)a
  @rows ~w(call_id microunits tokens receipt_ref)a
  def request(instance, principal, action, body) do
    function = Enum.find(@actions, &(Atom.to_string(&1) == action))

    role =
      cond do
        action in ~w(import_open import_chunk import_preview import_activate history_correct history_list) ->
          :accounting

        action in ~w(archive_read archive_list) ->
          :application

        true ->
          :operator
      end

    roles = Map.get(principal, :roles, [:application])
    allowed = role in roles or (role == :application and :operator in roles)

    with true <- function != nil and allowed,
         {:ok, native} <- convert(body, @fields),
         {:ok, native} <- rows(native) do
      apply(Loom.Lifecycle, function, [instance, principal.context, native])
    else
      false -> {:error, %{code: :forbidden}}
      error -> error
    end
  end

  defp convert(body, fields) when is_map(body) do
    names = Map.new(fields, &{Atom.to_string(&1), &1})

    if Enum.all?(Map.keys(body), &Map.has_key?(names, &1)),
      do: {:ok, Map.new(body, fn {k, v} -> {names[k], if(v == nil, do: :null, else: v)} end)},
      else: {:error, %{code: :invalid_request}}
  end

  defp convert(_, _), do: {:error, %{code: :invalid_request}}

  defp rows(%{rows: rows} = native) when is_list(rows) and length(rows) in 1..64 do
    result = Enum.map(rows, &convert(&1, @rows))

    if Enum.all?(result, &match?({:ok, _}, &1)),
      do: {:ok, %{native | rows: Enum.map(result, &elem(&1, 1))}},
      else: {:error, %{code: :invalid_request}}
  end

  defp rows(%{state: state} = native) when state in ["open", "draining"],
    do: {:ok, %{native | state: if(state == "open", do: :open, else: :draining)}}

  defp rows(native), do: {:ok, native}
end
