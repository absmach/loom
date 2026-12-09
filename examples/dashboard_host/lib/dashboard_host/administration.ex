# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.Administration do
  @moduledoc "Durable host administration, with scoped roles, revision checks and command receipts."
  @workspaces ~w(studio review sandbox)
  @defaults %{
    "studio" => "Studio",
    "review" => "Review workspace",
    "sandbox" => "Sandbox · separate instance"
  }

  def defaults(workspace),
    do: %{
      "label" => @defaults[workspace],
      "members" => %{"demo-operator" => "owner"},
      "webhooks" => %{},
      "audit" => []
    }

  def snapshot(workspace) when workspace in @workspaces do
    with {:ok, _, rows} <-
           query(
             "SELECT revision,data::text FROM public.dashboard_host_workspaces WHERE workspace_id=$1",
             [workspace]
           ) do
      case rows do
        [] -> {:ok, 0, defaults(workspace)}
        [{revision, json}] -> {:ok, revision, Jason.decode!(json)}
      end
    end
  end

  def snapshot(_), do: {:error, :forbidden}

  def role(workspace, actor) do
    case snapshot(workspace) do
      {:ok, _, data} -> data["members"][actor]
      _ -> nil
    end
  end

  def catalog(access, section) do
    with {:ok, revision, data} <- snapshot(access.workspace),
         role when role in ["owner", "operator", "viewer"] <-
           data["members"][access.context.actor.id] do
      editable = role == "owner" and Application.get_env(:dashboard_host, :allow_actions, true)

      entries =
        case section do
          :settings ->
            [
              %{
                id: "evidence",
                label: "Evidence and display",
                details: [
                  %{label: "Event retention", value: retention()},
                  %{
                    label: "Redaction",
                    value: "Host redaction before captured activity is stored"
                  },
                  %{label: "Display timezone", value: "UTC"}
                ]
              }
            ]

          :organization ->
            for {actor, member_role} <- Enum.sort(data["members"]),
                do: %{
                  id: actor,
                  label: actor,
                  status: String.capitalize(member_role),
                  details: [%{label: "Scope", value: data["label"]}]
                }

          :webhooks ->
            for {id, h} <- Enum.sort(data["webhooks"]),
                do: %{
                  id: id,
                  label: h["label"],
                  status: if(h["enabled"], do: "Enabled", else: "Disabled"),
                  path:
                    if(editable,
                      do: "/demo/webhooks/#{id}/credentials?workspace=#{access.workspace}"
                    ),
                  details: [
                    %{label: "Event", value: h["event"]},
                    %{label: "Workflow", value: h["template"]},
                    %{label: "Endpoint", value: "/hooks/#{id}"},
                    %{label: "Signing", value: "HMAC-SHA256 · timestamp required"}
                  ]
                }
        end

      {:ok, templates} = DashboardHost.Access.schedule_templates(access)
      audit = if role == "owner", do: Enum.map(data["audit"], &atom_audit/1), else: []

      {:ok,
       %{
         revision: revision,
         editable: editable,
         entries: entries,
         audit: audit,
         audit_available: role == "owner",
         templates:
           Enum.map(
             templates,
             &Map.put(Map.take(&1, [:id, :label]), :digest, template_digest(&1))
           ),
         deliveries: if(section == :webhooks, do: deliveries(access), else: [])
       }}
    else
      _ -> {:error, :forbidden}
    end
  end

  def command(
        access,
        section,
        %{command_id: id, expected_revision: revision, fields: fields} = command
      ) do
    if Application.get_env(:dashboard_host, :allow_actions, true) and valid_id?(id) and
         is_integer(revision) and
         is_map(fields) and byte_size(Jason.encode!(fields)) <= 8192 and
         valid_text?(fields["reason"], 512) do
      transaction(fn c ->
        workspace = access.workspace

        {:ok, _} =
          q(
            c,
            "INSERT INTO public.dashboard_host_workspaces(workspace_id,data) VALUES($1,$2::jsonb) ON CONFLICT DO NOTHING",
            [workspace, Jason.encode!(defaults(workspace))]
          )

        {:ok, _, [{current, encoded}]} =
          q(
            c,
            "SELECT revision,data::text FROM public.dashboard_host_workspaces WHERE workspace_id=$1 FOR UPDATE",
            [workspace]
          )

        data = Jason.decode!(encoded)
        binding = digest({access.context.actor.id, section, command})

        {:ok, _, previous} =
          q(
            c,
            "SELECT binding,receipt::text FROM public.dashboard_host_admin_commands WHERE workspace_id=$1 AND command_id=$2",
            [workspace, id]
          )

        cond do
          data["members"][access.context.actor.id] != "owner" ->
            {:error, :forbidden}

          previous != [] ->
            case previous do
              [{^binding, saved}] -> {:ok, Jason.decode!(saved)}
              _ -> {:error, :idempotency_conflict}
            end

          current != revision ->
            {:error, :stale_revision}

          true ->
            with {:ok, updated} <- change(data, section, fields, access) do
              audit = %{
                "action" => fields["action"],
                "actor" => access.context.actor.id,
                "reason" => fields["reason"],
                "command_id" => id,
                "at" => System.os_time(:millisecond)
              }

              updated = Map.put(updated, "audit", Enum.take([audit | data["audit"]], 20))

              receipt = %{
                "command_id" => id,
                "revision" => current + 1,
                "actor" => access.context.actor.id
              }

              {:ok, 1} =
                q(
                  c,
                  "UPDATE public.dashboard_host_workspaces SET revision=$2,data=$3::jsonb WHERE workspace_id=$1",
                  [workspace, current + 1, Jason.encode!(updated)]
                )

              {:ok, 1} =
                q(
                  c,
                  "INSERT INTO public.dashboard_host_admin_commands VALUES($1,$2,$3,$4::jsonb)",
                  [workspace, id, binding, Jason.encode!(receipt)]
                )

              {:ok, receipt}
            end
        end
      end)
    else
      {:error, :invalid_command}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp change(data, :settings, %{"action" => "settings", "label" => label}, _) do
    if valid_text?(label, 160),
      do: {:ok, Map.put(data, "label", String.trim(label))},
      else: {:error, :invalid_label}
  end

  defp change(
         data,
         :organization,
         %{"action" => "organization", "actor" => actor, "role" => role},
         _
       )
       when role in ~w(viewer operator owner removed) do
    members =
      if role == "removed",
        do: Map.delete(data["members"], actor),
        else: Map.put(data["members"], actor, role)

    cond do
      not valid_text?(actor, 160) -> {:error, :invalid_actor}
      map_size(members) > 100 -> {:error, :limit_exceeded}
      not Enum.any?(members, fn {_, r} -> r == "owner" end) -> {:error, :last_owner}
      true -> {:ok, Map.put(data, "members", members)}
    end
  end

  defp change(
         data,
         :webhooks,
         %{
           "action" => "webhooks",
           "label" => label,
           "event" => event,
           "template" => template,
           "template_digest" => expected
         },
         access
       ) do
    with true <-
           valid_text?(label, 160) and valid_text?(event, 160) and map_size(data["webhooks"]) < 50,
         {:ok, templates} <- DashboardHost.Access.schedule_templates(access),
         t when not is_nil(t) <- Enum.find(templates, &(&1.id == template)),
         true <- template_digest(t) == expected,
         {:ok, encoded} <- :loom_pg_codec.encode(Map.take(t, [:definition, :input])) do
      id = "hook-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

      hook = %{
        "label" => label,
        "event" => event,
        "template" => template,
        "enabled" => false,
        "owner" => access.context.actor.id,
        "frozen" => Base.encode64(encoded)
      }

      {:ok, put_in(data, ["webhooks", id], hook)}
    else
      _ -> {:error, :invalid_webhook}
    end
  end

  defp change(
         data,
         :webhooks,
         %{"action" => "toggle_webhook", "id" => id, "enabled" => enabled},
         _
       )
       when enabled in ["true", "false"] do
    if data["webhooks"][id],
      do: {:ok, put_in(data, ["webhooks", id, "enabled"], enabled == "true")},
      else: {:error, :not_found}
  end

  defp change(_, _, _, _), do: {:error, :invalid_command}

  def webhook(id) do
    with true <- valid_id?(id),
         {:ok, _, [{workspace, json}]} <-
           query(
             "SELECT workspace_id,data::text FROM public.dashboard_host_workspaces WHERE data->'webhooks' ? $1",
             [id]
           ) do
      data = Jason.decode!(json)
      {:ok, workspace, data["webhooks"][id]}
    else
      _ -> {:error, :not_found}
    end
  end

  def signing_key(id),
    do:
      :crypto.mac(
        :hmac,
        :sha256,
        Application.fetch_env!(:dashboard_host, :receipt_key),
        "webhook-signing-v1:" <> id
      )
      |> Base.encode16(case: :lower)

  def deliveries(access) do
    case query(
           "SELECT event_id,webhook_id,status,workflow_id FROM public.dashboard_host_deliveries WHERE workspace_id=$1 ORDER BY received_at DESC,event_id LIMIT 20",
           [access.workspace]
         ) do
      {:ok, _, rows} ->
        Enum.map(rows, fn {event, hook, status, run} ->
          %{
            event_id: event,
            webhook_id: hook,
            status: status,
            workflow_id: if(run == :null, do: nil, else: run)
          }
        end)

      _ ->
        []
    end
  end

  def query(sql, args), do: with_connection(&q(&1, sql, args))
  def q(c, sql, args), do: :loom_pg_connection.query(c, sql, args)

  def transaction(fun) do
    with_connection(fn c ->
      {:ok, _, _} = q(c, "BEGIN", [])

      try do
        result = fun.(c)
        {:ok, _, _} = q(c, if(match?({:ok, _}, result), do: "COMMIT", else: "ROLLBACK"), [])
        result
      catch
        kind, reason ->
          q(c, "ROLLBACK", [])
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end)
  end

  defp with_connection(fun) do
    {:postgres, pool} = DashboardHost.Storage.backend()
    :loom_pg_pool.with_connection(pool, fun)
  end

  def digest(term), do: :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))

  def template_digest(template),
    do: Base.encode16(digest(Map.take(template, [:definition, :input])), case: :lower)

  defp valid_id?(id),
    do: is_binary(id) and byte_size(id) in 1..256 and Regex.match?(~r/\A[a-zA-Z0-9_-]+\z/, id)

  defp valid_text?(text, size),
    do:
      is_binary(text) and byte_size(text) in 1..size and String.valid?(text) and
        String.trim(text) != ""

  defp retention do
    case Application.get_env(:dashboard_host, :event_history_limit) do
      nil -> "All events retained"
      n -> "Latest #{n} events per new run"
    end
  end

  defp atom_audit(a),
    do: %{
      action: a["action"],
      actor: a["actor"],
      reason: a["reason"],
      command_id: a["command_id"],
      at: a["at"]
    }
end
