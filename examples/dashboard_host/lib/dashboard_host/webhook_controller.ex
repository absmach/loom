# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.WebhookBody do
  @moduledoc false
  def read_body(conn, opts) do
    case Plug.Conn.read_body(conn, opts) do
      {status, body, conn} when status in [:ok, :more] ->
        if String.starts_with?(conn.request_path, "/hooks/") do
          raw = (conn.assigns[:webhook_body] || "") <> body
          if byte_size(raw) > 65_536, do: raise(Plug.Parsers.RequestTooLargeError)
          {status, body, Plug.Conn.assign(conn, :webhook_body, raw)}
        else
          {status, body, conn}
        end

      other ->
        other
    end
  end
end

defmodule DashboardHost.WebhookController do
  use Phoenix.Controller, formats: [:json]
  alias DashboardHost.Administration, as: Admin

  def credentials(conn, %{"id" => id, "workspace" => workspace}) do
    with {:ok, access} <- DashboardHost.Access.resolve_target(get_session(conn), workspace),
         "owner" <- Admin.role(workspace, access.context.actor.id),
         {:ok, ^workspace, _} <- Admin.webhook(id) do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> json(%{
        endpoint: "/hooks/#{id}",
        signing_key: Admin.signing_key(id),
        headers: %{
          "x-loom-timestamp" => "Unix seconds",
          "x-loom-signature" => "hex HMAC-SHA256(signing_key, timestamp + '.' + raw JSON body)"
        },
        body: %{id: "unique-event-id", type: "configured event type", input: %{}}
      })
    else
      _ -> conn |> put_status(403) |> json(%{error: "forbidden"})
    end
  end

  def receive_event(conn, %{"id" => id}) do
    with {:ok, workspace, hook} <- Admin.webhook(id),
         true <- hook["enabled"],
         true <- signature?(conn, id),
         {:ok, payload} <- Jason.decode(conn.assigns[:webhook_body] || ""),
         true <- valid_payload?(payload, hook),
         {:ok, access} <-
           DashboardHost.Access.resolve_target(
             %{"demo_user" => actor_session(hook["owner"])},
             workspace
           ),
         true <- Admin.role(workspace, hook["owner"]) in ["owner", "operator"],
         {:ok, result} <- deliver(access, id, hook, payload) do
      conn |> put_status(202) |> json(result)
    else
      {:error, :idempotency_conflict} ->
        conn |> put_status(409) |> json(%{error: "event_id_conflict"})

      {:error, :unavailable} ->
        conn |> put_status(503) |> json(%{error: "temporarily_unavailable"})

      {:error, _} ->
        conn |> put_status(422) |> json(%{error: "delivery_rejected"})

      _ ->
        conn |> put_status(403) |> json(%{error: "invalid_or_disabled_webhook"})
    end
  rescue
    _ -> conn |> put_status(503) |> json(%{error: "temporarily_unavailable"})
  end

  defp actor_session("demo-operator"), do: "operator"
  defp actor_session(actor), do: actor

  defp signature?(conn, id) do
    with [time] <- get_req_header(conn, "x-loom-timestamp"),
         {seconds, ""} <- Integer.parse(time),
         true <- abs(System.os_time(:second) - seconds) <= 300,
         [signature] <- get_req_header(conn, "x-loom-signature"),
         {:ok, supplied} <- Base.decode16(signature, case: :mixed) do
      expected =
        :crypto.mac(
          :hmac,
          :sha256,
          Admin.signing_key(id),
          time <> "." <> (conn.assigns[:webhook_body] || "")
        )

      byte_size(supplied) == 32 and Plug.Crypto.secure_compare(supplied, expected)
    else
      _ -> false
    end
  end

  defp valid_payload?(%{"id" => id, "type" => type, "input" => input}, hook),
    do:
      is_binary(id) and byte_size(id) in 1..160 and String.valid?(id) and type == hook["event"] and
        is_map(input)

  defp valid_payload?(_, _), do: false

  defp deliver(access, id, hook, payload) do
    binding = Admin.digest(payload)
    {:ok, frozen} = :loom_pg_codec.decode(Base.decode64!(hook["frozen"]))
    command_id = "hook-" <> Base.encode16(Admin.digest({id, payload["id"]}), case: :lower)

    command =
      Loom.Workflow.submission(
        frozen.definition,
        command_id,
        command_id,
        Map.merge(frozen.input, payload["input"])
      )

    {:ok, encoded} = :loom_pg_codec.encode(command)

    with {:ok, saved} <-
           Admin.transaction(fn c ->
             # One immutable command per event survives a lost response or caller restart.
             {:ok, _} =
               Admin.q(
                 c,
                 "INSERT INTO public.dashboard_host_deliveries(webhook_id,event_id,workspace_id,binding,command,status,received_at) VALUES($1,$2,$3,$4,$5,'pending',$6) ON CONFLICT DO NOTHING",
                 [
                   id,
                   payload["id"],
                   access.workspace,
                   binding,
                   encoded,
                   System.os_time(:millisecond)
                 ]
               )

             {:ok, _, [{stored_binding, stored_command, status, run}]} =
               Admin.q(
                 c,
                 "SELECT binding,command,status,workflow_id FROM public.dashboard_host_deliveries WHERE webhook_id=$1 AND event_id=$2",
                 [id, payload["id"]]
               )

             if stored_binding == binding,
               do: {:ok, {stored_command, status, run}},
               else: {:error, :idempotency_conflict}
           end) do
      case saved do
        {_, "accepted", run} ->
          {:ok, %{workflow_id: run, duplicate: true}}

        {bytes, _, _} ->
          {:ok, exact} = :loom_pg_codec.decode(bytes)

          case Loom.submit(access.instance, access.context, exact) do
            {:ok, receipt} ->
              {:ok, 1} =
                Admin.query(
                  "UPDATE public.dashboard_host_deliveries SET status='accepted',workflow_id=$3 WHERE webhook_id=$1 AND event_id=$2",
                  [id, payload["id"], receipt.workflow_id]
                )

              {:ok, %{workflow_id: receipt.workflow_id, duplicate: false}}

            {:error, error} ->
              Admin.query(
                "UPDATE public.dashboard_host_deliveries SET status='blocked' WHERE webhook_id=$1 AND event_id=$2 AND status != 'accepted'",
                [id, payload["id"]]
              )

              {:error, error.code}
          end
      end
    end
  end
end
