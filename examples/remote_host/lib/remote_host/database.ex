# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule RemoteHost.Database do
  @moduledoc "Host-owned document SQL; business writes use the receipt's transaction context."

  def ready?(pool) do
    case :loom_pg_pool.with_connection(pool, fn connection ->
           :loom_pg_connection.query(
             connection,
             "SELECT operation_key, write_count, draft FROM public.remote_host_documents WHERE false",
             []
           )
         end) do
      {:ok, _, []} -> true
      _ -> false
    end
  end

  def commit(tx, envelope) do
    key =
      envelope
      |> Map.take([:instance_id, :scope, :operation_id])
      |> :erlang.term_to_binary([:deterministic])

    {:ok, 1, _, [{count, draft}]} =
      Loom.Effects.query(
        tx,
        "INSERT INTO public.remote_host_documents(operation_key,write_count,draft) VALUES($1,1,$2) " <>
          "ON CONFLICT(operation_key) DO UPDATE SET write_count=remote_host_documents.write_count+1 " <>
          "RETURNING write_count,draft",
        [key, "Remote draft"]
      )

    %{"draft" => draft, "writes" => count}
  end
end
