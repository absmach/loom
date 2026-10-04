defmodule Loom.Server.Router do
  @moduledoc "Bounded v1 JSON commands and queries, with reconnectable SSE event pages."
  @behaviour Plug
  import Plug.Conn

  @body_limit 131_072
  @cancel ~w(command_id expected_revision reason)
  @decision ~w(command_id expected_revision gate_id candidate_digest evidence_digest policy_version decision receipt_ref)
  @fields %{
    "command_id" => :command_id,
    "expected_revision" => :expected_revision,
    "reason" => :reason,
    "gate_id" => :gate_id,
    "candidate_digest" => :candidate_digest,
    "evidence_digest" => :evidence_digest,
    "policy_version" => :policy_version,
    "decision" => :decision,
    "receipt_ref" => :receipt_ref
  }

  @impl true
  def init(options) do
    config = Map.new(options)
    _ = Map.fetch!(config, :instance)
    true = is_function(Map.fetch!(config, :authenticate), 1)

    for {{name, version}, definition} <- Map.fetch!(config, :workflows) do
      true = definition.name == name and definition.definition_version == version
      {:ok, _} = Loom.Workflow.validate(definition)
    end

    config
  end

  @impl true
  def call(conn, config) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with {:ok, principal} <- authenticate(conn, config),
         {:ok, conn, body} <- body(conn) do
      dispatch(conn, config, principal, body)
    else
      {:error, code} -> error(conn, code)
    end
  end

  defp authenticate(conn, config) do
    with ["Bearer " <> token] when byte_size(token) in 1..4096 <-
           get_req_header(conn, "authorization"),
         {:ok, %{context: context, workflows: workflows} = principal}
         when is_map(context) and is_list(workflows) <- config.authenticate.(token) do
      {:ok, principal}
    else
      _ -> {:error, :unauthorized}
    end
  rescue
    _ -> {:error, :unauthorized}
  catch
    _, _ -> {:error, :unauthorized}
  end

  defp body(%{method: "POST"} = conn) do
    with [content_type] <- get_req_header(conn, "content-type"),
         "application/json" <- content_type |> String.split(";") |> hd() |> String.trim() do
      case read_body(conn, length: @body_limit, read_length: @body_limit, read_timeout: 5_000) do
        {:ok, bytes, conn} when byte_size(bytes) <= @body_limit ->
          case Jason.decode(bytes) do
            {:ok, value} when is_map(value) -> {:ok, conn, value}
            _ -> {:error, :invalid_request}
          end

        {:more, _, _} ->
          {:error, :request_too_large}

        {:ok, _, _} ->
          {:error, :request_too_large}

        {:error, _} ->
          {:error, :invalid_request}
      end
    else
      _ -> {:error, :unsupported_media_type}
    end
  end

  defp body(conn), do: {:ok, conn, %{}}

  defp dispatch(%{method: "POST", path_info: ["v1", "runs"]} = conn, config, p, body) do
    with :ok <- keys(body, ~w(command_id workflow version host_run_id input)),
         key = {body["workflow"], body["version"]},
         true <- key in p.workflows,
         {:ok, definition} <- Map.fetch(config.workflows, key),
         {:ok, input} <- native_input(body["input"]) do
      command =
        Loom.Workflow.submission(
          definition,
          body["command_id"],
          body["host_run_id"],
          input
        )

      result(conn, Loom.submit(config.instance, p.context, command))
    else
      false -> error(conn, :forbidden)
      :error -> error(conn, :unknown_workflow)
      {:error, code} -> error(conn, code)
    end
  end

  defp dispatch(%{method: "GET", path_info: ["v1", "runs", id]} = conn, config, p, _) do
    result(conn, Loom.get(config.instance, p.context, id))
  end

  defp dispatch(
         %{method: "GET", path_info: ["v1", "runs", id, "events"]} = conn,
         config,
         p,
         _
       ) do
    with {:ok, options} <- event_options(conn),
         {:ok, page} <- Loom.events(config.instance, p.context, id, options) do
      if "text/event-stream" in get_req_header(conn, "accept") do
        frames =
          Enum.map(page.events, fn event ->
            [
              "id: ",
              to_string(event.sequence),
              "\nevent: ",
              event.type,
              "\ndata: ",
              Jason.encode!(json_value(event)),
              "\n\n"
            ]
          end)

        conn
        |> put_resp_content_type("text/event-stream")
        |> send_resp(200, ["retry: 1000\n\n", frames, ": reconnect for more events\n\n"])
      else
        result(conn, {:ok, page})
      end
    else
      {:error, %{code: code} = detail} -> error(conn, code, detail)
      {:error, code} -> error(conn, code)
    end
  end

  defp dispatch(
         %{method: "POST", path_info: ["v1", "runs", id, action]} = conn,
         config,
         p,
         body
       )
       when action in ["cancel", "gate-decisions"] do
    fields = if action == "cancel", do: @cancel, else: @decision

    with :ok <- keys(body, fields),
         {:ok, body} <- decision(body) do
      command =
        Map.new(body, fn {key, value} -> {Map.fetch!(@fields, key), value} end)
        |> Map.merge(%{schema_version: 1, workflow_id: id})

      reply =
        if action == "cancel",
          do: Loom.cancel(config.instance, p.context, command),
          else: Loom.decide_gate(config.instance, p.context, command)

      result(conn, reply)
    else
      {:error, code} -> error(conn, code)
    end
  end

  defp dispatch(conn, _, _, _), do: error(conn, :not_found)

  defp decision(%{"decision" => "approve"} = body),
    do: {:ok, %{body | "decision" => :approve}}

  defp decision(%{"decision" => "reject"} = body),
    do: {:ok, %{body | "decision" => :reject}}

  defp decision(%{"decision" => _}), do: {:error, :invalid_request}
  defp decision(body), do: {:ok, body}

  defp keys(body, expected) do
    if Enum.sort(Map.keys(body)) == Enum.sort(expected),
      do: :ok,
      else: {:error, :invalid_request}
  end

  defp event_options(conn) do
    query = Plug.Conn.Query.decode(conn.query_string)
    headers = get_req_header(conn, "last-event-id")

    with true <- Enum.all?(Map.keys(query), &(&1 in ["after_sequence", "limit"])),
         true <- length(headers) <= 1,
         # On reconnect the last received event takes precedence over the URL.
         {:ok, cursor} <-
           integer(
             List.first(headers) || query["after_sequence"] || "0",
             0,
             9_007_199_254_740_991
           ),
         {:ok, limit} <- integer(query["limit"] || "100", 1, 100) do
      {:ok, [after_sequence: cursor, limit: limit]}
    else
      _ -> {:error, :invalid_request}
    end
  rescue
    _ -> {:error, :invalid_request}
  end

  defp integer(value, low, high) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n >= low and n <= high -> {:ok, n}
      _ -> :error
    end
  end

  defp integer(_, _, _), do: :error

  defp native_input(value) do
    {:ok, native_value(value, 0)}
  catch
    :input_too_deep -> {:error, :invalid_request}
  end

  # Jason uses nil; the engine's JSON contract uses :null. Bound this traversal
  # before native validation performs its own complete size/depth checks.
  defp native_value(_, depth) when depth > 24, do: throw(:input_too_deep)
  defp native_value(nil, _), do: :null

  defp native_value(value, depth) when is_map(value),
    do: Map.new(value, fn {key, child} -> {key, native_value(child, depth + 1)} end)

  defp native_value(value, depth) when is_list(value),
    do: Enum.map(value, &native_value(&1, depth + 1))

  defp native_value(value, _), do: value

  defp result(conn, {:ok, value}), do: json(conn, 200, value)
  defp result(conn, {:error, %{code: code} = detail}), do: error(conn, code, detail)

  defp error(conn, code, detail \\ %{}) do
    status =
      case code do
        :unauthorized ->
          401

        :forbidden ->
          403

        :not_found ->
          404

        :unknown_workflow ->
          404

        :request_too_large ->
          413

        :unsupported_media_type ->
          415

        :unavailable ->
          503

        code
        when code in [:idempotency_conflict, :stale_revision, :cursor_expired, :cursor_ahead] ->
          409

        _ ->
          422
      end

    conn = if status == 401, do: put_resp_header(conn, "www-authenticate", "Bearer"), else: conn
    # These public cursor bounds let clients recover a snapshot after retention.
    # Do not serialize arbitrary exception terms or host policy details.
    public = Map.take(detail, [:oldest_cursor, :latest_cursor]) |> Map.put(:code, code)
    json(conn, status, %{schema_version: 1, error: public})
  end

  defp json(conn, status, value) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(json_value(value)))
  end

  # Native protocol nulls must remain JSON null, including inside projections.
  defp json_value(:null), do: nil

  defp json_value(value) when is_map(value),
    do: Map.new(value, fn {k, v} -> {k, json_value(v)} end)

  defp json_value(value) when is_list(value), do: Enum.map(value, &json_value/1)
  defp json_value(value), do: value
end
