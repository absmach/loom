# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.PostgresEffects do
  @moduledoc "Host SQL for drafts and immutable original submission acknowledgements."

  def ready?(pool) do
    match?(
      {:ok, _, []},
      query(
        pool,
        "SELECT operation_key, output FROM public.dashboard_host_drafts WHERE false",
        []
      )
    ) and
      match?(
        {:ok, _, []},
        query(
          pool,
          "SELECT operation_key, binding, result FROM public.dashboard_host_submissions WHERE false",
          []
        )
      )
  end

  def commit(tx, envelope, output) do
    {:ok, payload} = :loom_pg_codec.encode(output)

    {:ok, 1} =
      Loom.Effects.query(
        tx,
        "INSERT INTO public.dashboard_host_drafts(operation_key,output) VALUES($1,$2) " <>
          "ON CONFLICT(operation_key) DO UPDATE SET output=EXCLUDED.output",
        [key(envelope), payload]
      )

    output
  end

  def remember_submission(pool, envelope, result) do
    with {:ok, payload} <- :loom_pg_codec.encode(result),
         {:ok, 1, _, [{saved}]} <-
           query(
             pool,
             "INSERT INTO public.dashboard_host_submissions(operation_key,binding,result) VALUES($1,$2,$3) " <>
               "ON CONFLICT(operation_key) DO UPDATE SET operation_key=EXCLUDED.operation_key " <>
               "WHERE dashboard_host_submissions.binding=EXCLUDED.binding RETURNING result",
             [key(envelope), submission_binding(envelope), payload]
           ),
         {:ok, original} <- :loom_pg_codec.decode(saved) do
      original
    else
      _ -> nil
    end
  end

  def submission(pool, envelope) do
    read(
      pool,
      "SELECT result FROM public.dashboard_host_submissions WHERE operation_key=$1 AND binding=$2",
      [key(envelope), submission_binding(envelope)]
    )
  end

  def document(pool, envelope) do
    read(pool, "SELECT output FROM public.dashboard_host_drafts WHERE operation_key=$1", [
      key(envelope)
    ])
  end

  defp read(pool, sql, params) do
    with {:ok, _, [{payload}]} <- query(pool, sql, params),
         {:ok, value} <- :loom_pg_codec.decode(payload) do
      value
    else
      _ -> nil
    end
  end

  defp query(pool, sql, params) do
    :loom_pg_pool.with_connection(pool, fn connection ->
      :loom_pg_connection.query(connection, sql, params)
    end)
  end

  defp key(envelope),
    do:
      :erlang.term_to_binary(Map.take(envelope, [:instance_id, :scope, :operation_id]), [
        :deterministic
      ])

  defp submission_binding(envelope),
    do:
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary(Map.delete(envelope, :result), [:deterministic])
      )
end
