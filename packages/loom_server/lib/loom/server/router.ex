# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Router do
  @moduledoc "Bounded v1 JSON commands and queries, with reconnectable SSE event pages."
  @behaviour Plug
  import Plug.Conn
  alias Loom.Server.{Query, Command, Access}

  @admin %{
    "capacity" => {:capacity, :set_capacity, :capacity_result},
    "outstanding-capacity" =>
      {:outstanding_capacity, :set_outstanding_capacity, :outstanding_capacity_result},
    "budget" => {:budget, :set_budget, :budget_result},
    "worker-build" => {:worker_build, :set_worker_build, :worker_build_result}
  }

  @body_limit 131_072
  @deployment_limit 1_048_576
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

  @discovery %{
    "sessions" => {:sessions, :sessions},
    "run-aggregates" => {:aggregate, :aggregate},
    "run-history" => {:history, :history},
    "attention" => {:attention, :attention},
    "events" => {:discovery, :event_feed},
    "scheduled-runs" => {:discovery, :scheduled_runs}
  }
  @recovery %{
    "retry" => :retry,
    "resume" => :resume,
    "reconcile" => :reconcile,
    "cancel-effect" => :cancel_effect,
    "schedule-retry" => :schedule_retry,
    "cancel-retry" => :cancel_retry,
    "pause" => :pause,
    "unpause" => :unpause,
    "resolve-step" => :resolve_step,
    "reschedule" => :reschedule_timer,
    "breakpoints" => :set_breakpoints,
    "scores" => :score_run,
    "answers" => :answer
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
    |> Map.put(:read_tokens, Loom.Server.ReadToken.config!(Map.get(config, :read_tokens, [])))
    |> Map.put(:cors, cors!(Map.get(config, :cors, [])))
    |> Loom.Server.Authoring.init()
  end

  # Browser origins allowed to call the API (exact `scheme://host[:port]` strings).
  defp cors!(%MapSet{} = origins), do: origins

  defp cors!(options) do
    origins = Keyword.get(options, :origins, [])

    true =
      is_list(origins) and Enum.all?(origins, &(is_binary(&1) and &1 =~ ~r{^https?://[^/]+$}))

    MapSet.new(origins)
  end

  @cors_headers "authorization, content-type, last-event-id, mcp-session-id, traceparent"

  # A preflight from an allowed origin is answered before authentication.
  defp cors(conn, config) do
    case get_req_header(conn, "origin") do
      [origin] ->
        if MapSet.member?(Map.get(config, :cors, MapSet.new()), origin) do
          conn
          |> put_resp_header("access-control-allow-origin", origin)
          |> put_resp_header("vary", "origin")
          |> put_resp_header("access-control-expose-headers", "mcp-session-id")
        else
          conn
        end

      _ ->
        conn
    end
  end

  @impl true
  # Everything but the API belongs to the host's web interface, if there is one.
  def call(%{path_info: path} = conn, %{browser: browser})
      when path == [] or hd(path) not in ["v1", "health"],
      do: browser.(conn)

  def call(%{method: "GET", path_info: ["health", "live"]} = conn, _config) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("application/json")
    |> send_resp(200, ~s({"live":true}))
  end

  def call(%{method: "GET", path_info: ["health", "ready"]} = conn, config) do
    ready = Loom.Service.ready?(config.instance)

    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("application/json")
    |> send_resp(if(ready, do: 200, else: 503), Jason.encode!(%{ready: ready}))
  end

  # Inbound webhooks: the provider's signature is the authority, and the event is
  # published as the source's configured context (Loom.Server.Webhooks).
  def call(%{method: "POST", path_info: ["v1", "webhooks", name]} = conn, config) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case Loom.Server.Webhooks.receive(
           config.instance,
           Map.get(config, :webhooks, %{}),
           name,
           conn
         ) do
      {:reply, status, body} -> json(conn, status, body)
      {:error, %{code: code} = detail} -> error(conn, code, detail)
      {:error, code} -> error(conn, code)
    end
  end

  # Waitpoint tokens are their own authority: no bearer credential is read.
  def call(%{method: "POST", path_info: ["v1", "waitpoints", token]} = conn, config) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    reply =
      case body(conn) do
        # `wait_ms`: completed before the step waits, the token is held until it does.
        {:ok, _conn, %{"value" => value} = b}
        when map_size(b) == 1 or (map_size(b) == 2 and is_map_key(b, "wait_ms")) ->
          case {Command.input(value), Map.get(b, "wait_ms", 0)} do
            {{:ok, native}, wait} when is_integer(wait) and wait in 0..60_000 ->
              Loom.complete_waitpoint(config.instance, token, native, wait_ms: wait)

            _ ->
              {:error, %{code: :invalid_request}}
          end

        {:ok, _conn, _} ->
          {:error, %{code: :invalid_request}}

        {:error, code} ->
          {:error, %{code: code}}
      end

    case reply do
      {:ok, _} -> json(conn, 200, %{schema_version: 1, completed: true})
      {:error, %{code: code} = detail} -> error(conn, code, detail)
    end
  end

  def call(%{method: "OPTIONS"} = conn, config) do
    conn = cors(conn, config)

    if get_resp_header(conn, "access-control-allow-origin") == [] do
      send_resp(conn, 403, "")
    else
      conn
      |> put_resp_header("access-control-allow-methods", "GET, POST, DELETE")
      |> put_resp_header("access-control-allow-headers", @cors_headers)
      |> put_resp_header("access-control-max-age", "600")
      |> send_resp(204, "")
    end
  end

  def call(conn, config) do
    conn = conn |> put_resp_header("cache-control", "no-store") |> cors(config)
    # Plug.Conn keeps path_info percent-encoded. Decode each already-split
    # segment once, as Plug.Router does, so generated loop IDs containing
    # slashes remain one identity rather than additional route components.
    conn = %{conn | path_info: Enum.map(conn.path_info, &URI.decode/1)}

    with {:ok, principal} <- authenticate(conn, config),
         :ok <- route_access(conn, principal),
         :ok <- command_query(conn),
         {:ok, conn, body} <- body(conn) do
      parent =
        case get_req_header(conn, "traceparent") do
          [value] -> value
          _ -> nil
        end

      Loom.Tracing.http(config.instance, parent, fn -> dispatch(conn, config, principal, body) end)
    else
      {:error, %{code: code} = detail} -> error(conn, code, detail)
      {:error, code} -> error(conn, code)
    end
  end

  # A run read token reads only its own runs.
  defp route_access(%{method: "GET", path_info: ["v1", "runs", id | rest]}, %{read_runs: runs})
       when rest in [[], ["stream"]] do
    if id in runs, do: :ok, else: {:error, :forbidden}
  end

  defp route_access(_, %{read_runs: _}), do: {:error, :forbidden}

  defp route_access(%{path_info: ["v1", "capabilities"]}, _), do: :ok

  defp route_access(%{path_info: ["v1", "worker" | _]}, p) do
    if Access.worker?(p), do: :ok, else: {:error, :forbidden}
  end

  defp route_access(_, p) do
    if Access.worker?(p), do: {:error, :forbidden}, else: :ok
  end

  defp command_query(%{method: "POST"} = conn) do
    case Query.decode(conn.query_string, :none) do
      {:ok, []} -> :ok
      error -> error
    end
  end

  defp command_query(_), do: :ok

  defp authenticate(conn, config) do
    with ["Bearer " <> token] when byte_size(token) in 1..4096 <-
           get_req_header(conn, "authorization"),
         {:ok, %{context: context, workflows: workflows} = principal}
         when is_map(context) and (is_list(workflows) or workflows == :all) <-
           credential(config, token),
         true <- Access.valid?(principal) do
      {:ok, principal}
    else
      _ -> {:error, :unauthorized}
    end
  rescue
    _ -> {:error, :unauthorized}
  catch
    _, _ -> {:error, :unauthorized}
  end

  # Attempt tokens minted for push endpoints never reach the host's resolver.
  defp credential(config, "loom-push." <> _ = token),
    do: Loom.Server.Push.authenticate(Map.get(config, :push, []), token)

  defp credential(config, "loom-read." <> _ = token),
    do: Loom.Server.ReadToken.authenticate(config.read_tokens, token)

  defp credential(config, token), do: config.authenticate.(token)

  defp body(%{method: "POST"} = conn) do
    with [content_type] <- get_req_header(conn, "content-type"),
         "application/json" <- content_type |> String.split(";") |> hd() |> String.trim() do
      limit = body_limit(conn)

      case read_body(conn, length: limit, read_length: limit, read_timeout: 5_000) do
        {:ok, bytes, conn} when byte_size(bytes) <= limit ->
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

  # A deployment holds several definitions, each as large as another request's body.
  defp body_limit(%{path_info: ["v1", "deployments"]}), do: @deployment_limit
  defp body_limit(_), do: @body_limit

  defp dispatch(%{method: "GET", path_info: ["v1", "authoring", "schema"]} = conn, _config, _p, _) do
    query(conn, :none, fn _ ->
      {:ok,
       %{
         schema_version: 1,
         capabilities: Loom.Authoring.capabilities(),
         definition: Loom.Authoring.schema()
       }}
    end)
  end

  defp dispatch(
         %{method: "GET", path_info: ["v1", "authoring", "catalogue"]} = conn,
         config,
         p,
         _
       ) do
    query(conn, :authoring, fn opts -> Loom.Server.Authoring.catalogue(config, p, opts) end)
  end

  defp dispatch(
         %{method: "POST", path_info: ["v1", "authoring", "validate"]} = conn,
         config,
         p,
         body
       ) do
    result(conn, Loom.Server.Authoring.validate(config, p, body))
  end

  # Deployments, only where the host turned them on (Loom.Server.Deployments).
  defp dispatch(
         %{path_info: ["v1", "deployments" | rest], method: method} = conn,
         %{deployments: true} = config,
         p,
         body
       ) do
    alias Loom.Server.Deployments

    case {method, rest} do
      {"GET", []} ->
        query(conn, :none, fn _ -> Deployments.list(config, p) end)

      {"GET", [name, version]} ->
        query(conn, :none, fn _ -> Deployments.get(config, p, name, version) end)

      {"POST", []} ->
        with(:ok <- Access.check(p, :deploy), do: Deployments.deploy(config, p, body))
        |> then(&result(conn, &1))

      {"POST", ["retire"]} ->
        with(:ok <- Access.check(p, :retire), do: Deployments.retire(config, p, body))
        |> then(&result(conn, &1))

      _ ->
        error(conn, :not_found)
    end
  end

  # Virtual time, only on a development server (Loom.Server.Dev).
  defp dispatch(
         %{path_info: ["v1", "dev", "time" | rest], method: method} = conn,
         %{dev: true} = config,
         _,
         body
       ) do
    reply =
      case {method, rest, body} do
        {"GET", [], _} ->
          {:ok, Loom.Clock.status()}

        {"POST", ["advance"], %{"ms" => ms}} when is_integer(ms) and map_size(body) == 1 ->
          case Loom.Clock.advance(ms) do
            {:ok, _} -> {:ok, Loom.Clock.status()}
            {:error, code} -> {:error, %{code: code}}
          end

        {"POST", ["skip"], body} when map_size(body) == 0 ->
          skip()

        # Only while that run waits on time alone (a sleep, backoff or refill),
        # so a wait for a signal, answer or approval is never timed out.
        {"POST", ["skip"], %{"workflow_id" => id}} when is_binary(id) and map_size(body) == 1 ->
          if Loom.Clock.waits_on_time?(config.instance, id),
            do: skip(),
            else: {:ok, Map.put(Loom.Clock.status(), :skipped, false)}

        _ ->
          {:error, %{code: :invalid_request}}
      end

    result(conn, reply)
  end

  # Injected faults (Loom.Testing.inject_fault/2), only on a development server.
  defp dispatch(
         %{path_info: ["v1", "dev", "faults" | rest], method: method} = conn,
         %{dev: true} = config,
         _,
         body
       ) do
    reply =
      case {method, rest} do
        {"GET", []} ->
          {:ok, %{faults: Loom.Testing.faults(config.instance)}}

        {"POST", []} ->
          with {:ok, fault} <- Loom.Server.Dev.fault(body),
               do: Loom.Testing.inject_fault(config.instance, fault)

        {"POST", ["clear"]} ->
          :ok = Loom.Testing.clear_faults(config.instance)
          {:ok, %{faults: []}}

        _ ->
          {:error, %{code: :invalid_request}}
      end

    result(conn, reply)
  end

  defp dispatch(%{method: "POST", path_info: ["v1", "worker", action]} = conn, config, p, body) do
    reply =
      with :ok <- Loom.Server.Push.permit(p, action, body),
           do: Loom.Server.Workers.request(config.instance, p, action, body)

    Loom.Server.SeenWorkers.note(config.instance, p.context, action, body, reply)
    result(conn, reply)
  end

  defp dispatch(%{method: "GET", path_info: ["v1", "workers"]} = conn, config, p, _) do
    query(conn, :none, fn _ -> Loom.Workers.inventory(config.instance, p.context, %{}) end)
  end

  defp dispatch(%{method: "POST", path_info: ["v1", "lifecycle", action]} = conn, config, p, body) do
    result(conn, Loom.Server.Lifecycle.request(config.instance, p, action, body))
  end

  defp dispatch(%{method: "POST", path_info: ["v1", "pools", action]} = conn, config, p, body)
       when action in ["get", "configure"] do
    with :ok <- Access.check(p, :pools),
         {:ok, native} <- Loom.Server.Pools.decode(body) do
      function = if action == "get", do: :get, else: :configure
      result(conn, apply(Loom.Pools, function, [config.instance, p.context, native]))
    else
      error -> result(conn, error)
    end
  end

  defp dispatch(%{method: "POST", path_info: ["v1", "leases", action]} = conn, config, p, body)
       when action in ["get", "prepare", "activate", "release"] do
    {function, schema} =
      %{
        "get" => {:get, :lease_get},
        "prepare" => {:prepare, :lease_prepare},
        "activate" => {:activate, :lease_activate},
        "release" => {:release, :lease_release}
      }[action]

    with {:ok, native} <- Command.decode(body, schema) do
      result(
        conn,
        apply(Loom.Leases, function, [
          config.instance,
          p.context,
          Map.delete(native, :schema_version)
        ])
      )
    else
      error -> result(conn, error)
    end
  end

  defp dispatch(
         %{method: "POST", path_info: ["v1", "runs", id, "signals"]} = conn,
         config,
         p,
         body
       ) do
    command(conn, body, :signal, %{workflow_id: id}, &Loom.signal(config.instance, p.context, &1))
  end

  # Set or delete keys of the run's metadata; the last write wins.
  defp dispatch(
         %{method: "POST", path_info: ["v1", "runs", id, "metadata"]} = conn,
         config,
         p,
         body
       ) do
    reply =
      with :ok <- keys(body, ~w(updates), []),
           {:ok, updates} <- Command.input(body["updates"]) do
        Loom.update_metadata(config.instance, p.context, %{workflow_id: id, updates: updates})
      else
        {:error, %{code: _}} = error -> error
        _ -> {:error, %{code: :invalid_request}}
      end

    result(conn, reply)
  end

  # A query answered by the code of the run's running step; nothing is recorded.
  defp dispatch(
         %{method: "POST", path_info: ["v1", "runs", id, "queries"]} = conn,
         config,
         p,
         body
       ) do
    reply =
      with {:ok, q} <- Command.decode(body, :run_query) do
        Loom.query(
          config.instance,
          p.context,
          id,
          q.name,
          Map.get(q, :args, :null),
          Map.to_list(Map.take(q, [:timeout_ms]))
        )
      end

    result(conn, reply)
  end

  # A message for the run's inbox; queued until a journaled step receives it.
  defp dispatch(
         %{method: "POST", path_info: ["v1", "runs", id, "messages"]} = conn,
         config,
         p,
         body
       ) do
    command(
      conn,
      body,
      :message,
      %{workflow_id: id},
      &Loom.send_message(config.instance, p.context, &1)
    )
  end

  defp dispatch(%{method: "GET", path_info: ["v1", "capabilities"]} = conn, config, p, _) do
    query(conn, :none, fn _ ->
      {:ok, Access.capabilities(p, Map.get(config, :deployments) == true)}
    end)
  end

  defp dispatch(%{method: method, path_info: ["v1", "admin", resource]} = conn, config, p, body)
       when method in ["GET", "POST"] and is_map_key(@admin, resource) do
    {read, write, _} = Map.fetch!(@admin, resource)
    function = if method == "GET", do: read, else: write

    case Access.check(p, function) do
      :ok when method == "GET" ->
        query(conn, :none, fn _ -> apply(Loom, function, [config.instance, p.context]) end)

      :ok ->
        command(
          conn,
          body,
          function,
          %{},
          &apply(Loom, function, [config.instance, p.context, &1])
        )

      error ->
        result(conn, error)
    end
  end

  defp dispatch(
         %{method: "GET", path_info: ["v1", "admin", resource, "commands", id]} = conn,
         config,
         p,
         _
       )
       when is_map_key(@admin, resource) do
    {_, _, function} = Map.fetch!(@admin, resource)

    query(conn, :none, fn _ ->
      with :ok <- Access.check(p, function),
           do: apply(Loom, function, [config.instance, p.context, id])
    end)
  end

  defp dispatch(%{method: "GET", path_info: ["v1", resource]} = conn, config, p, _)
       when resource in ["executors", "resources", "telemetry", "rate-limits", "circuit-breakers"] do
    function =
      %{
        "executors" => :executors,
        "resources" => :resources,
        "telemetry" => :telemetry,
        "rate-limits" => :rate_limits,
        "circuit-breakers" => :circuit_breakers
      }[resource]

    query(conn, :none, fn _ ->
      with :ok <- Access.check(p, function),
           do: apply(Loom, function, [config.instance, p.context])
    end)
  end

  defp dispatch(
         %{method: "GET", path_info: ["v1", "runs", id, "measurements"]} = conn,
         config,
         p,
         _
       ) do
    query(conn, :measurements, fn options ->
      {metrics, options} = Keyword.pop(options, :metrics, [])
      Loom.measurements(config.instance, p.context, id, metrics, options)
    end)
  end

  defp dispatch(
         %{
           method: "POST",
           path_info: ["v1", "runs", id, "steps", step, "attempts", attempt, action]
         } = conn,
         config,
         p,
         body
       )
       when action in ["reports", "usage-corrections"] do
    function = if action == "reports", do: :report_attempt, else: :correct_usage

    case Access.check(p, function) do
      :ok ->
        command(
          conn,
          body,
          function,
          %{workflow_id: id, step_id: step, attempt_id: attempt},
          &apply(Loom, function, [config.instance, p.context, &1])
        )

      error ->
        result(conn, error)
    end
  end

  defp dispatch(
         %{
           method: "POST",
           path_info: ["v1", "runs", id, "steps", step, "attempts", attempt, "child-runs"]
         } = conn,
         config,
         p,
         body
       ) do
    has_span = Map.has_key?(body, "span_id")
    {span, body} = Map.pop(body, "span_id")
    parent = %{workflow_id: id, step_id: step, attempt_id: attempt}
    parent = if has_span, do: Map.put(parent, :span_id, span), else: parent

    reply =
      with {:ok, native} <- submission(config, p, body),
           do: Loom.submit_child(config.instance, p.context, native, parent)

    result(conn, reply)
  end

  defp dispatch(
         %{method: "POST", path_info: ["v1", "runs", id, "replay"]} = conn,
         config,
         p,
         body
       ) do
    reply =
      with :ok <- keys(body, ~w(command_id), ~w(input host_run_id)),
           {:ok, input} <-
             if(Map.has_key?(body, "input"), do: Command.input(body["input"]), else: {:ok, nil}) do
        command =
          %{schema_version: 1, command_id: body["command_id"], workflow_id: id}
          |> then(&if(input == nil, do: &1, else: Map.put(&1, :input, input)))
          |> then(
            &if(body["host_run_id"], do: Map.put(&1, :host_run_id, body["host_run_id"]), else: &1)
          )

        Loom.replay(config.instance, p.context, command)
      else
        {:error, %{code: _}} = error -> error
        {:error, code} -> {:error, %{code: code}}
      end

    result(conn, reply)
  end

  # A fork is a rewind that may start from a run that is still active.
  defp dispatch(
         %{method: "POST", path_info: ["v1", "runs", id, "fork"]} = conn,
         config,
         p,
         body
       ) do
    if is_map_key(body, "allow_active") do
      result(conn, {:error, %{code: :invalid_request}})
    else
      dispatch(
        %{conn | path_info: ["v1", "runs", id, "rewind"]},
        config,
        p,
        Map.put(body, "allow_active", true)
      )
    end
  end

  defp dispatch(
         %{method: "POST", path_info: ["v1", "runs", id, "rewind"]} = conn,
         config,
         p,
         body
       ) do
    reply =
      case {keys(body, ~w(command_id step_id), ~w(host_run_id journal step_inputs allow_active)),
            body["journal"], step_inputs(body["step_inputs"]), body["allow_active"]} do
        {:ok, journal, _, _} when journal not in [nil, "reuse", "fresh"] ->
          {:error, %{code: :invalid_request}}

        {:ok, _, :error, _} ->
          {:error, %{code: :invalid_request}}

        {:ok, _, _, active} when active not in [nil, true, false] ->
          {:error, %{code: :invalid_request}}

        {:ok, _, {:ok, inputs}, active} ->
          command =
            %{
              schema_version: 1,
              command_id: body["command_id"],
              workflow_id: id,
              step_id: body["step_id"]
            }
            |> then(
              &if(body["host_run_id"],
                do: Map.put(&1, :host_run_id, body["host_run_id"]),
                else: &1
              )
            )
            |> then(
              &case body["journal"] do
                "reuse" -> Map.put(&1, :journal, :reuse)
                "fresh" -> Map.put(&1, :journal, :fresh)
                nil -> &1
              end
            )
            |> then(&if(inputs, do: Map.put(&1, :step_inputs, inputs), else: &1))
            |> then(&if(active, do: Map.put(&1, :allow_active, true), else: &1))

          Loom.rewind(config.instance, p.context, command)

        {{:error, code}, _, _, _} ->
          {:error, %{code: code}}
      end

    result(conn, reply)
  end

  # Each item is a full submission body; items fail independently.
  # Message the key's active run, or start it with this submission (no command_id).
  defp dispatch(
         %{method: "POST", path_info: ["v1", "runs", "message-with-start"]} = conn,
         config,
         p,
         body
       ) do
    {message, rest} = Map.split(body, ~w(key message_id value))

    reply =
      with true <- Map.has_key?(message, "value") or {:error, %{code: :invalid_request}},
           {:ok, value} <- Command.input(message["value"]),
           {:ok, native} <-
             submission(config, p, Map.put(rest, "command_id", "message-with-start")) do
        Loom.message_with_start(config.instance, p.context, %{
          key: message["key"],
          message_id: message["message_id"],
          value: value,
          submission: native
        })
      end

    result(conn, reply)
  end

  defp dispatch(%{method: "POST", path_info: ["v1", "runs", "bulk"]} = conn, config, p, body) do
    reply =
      case body do
        %{"runs" => items} = b
        when map_size(b) == 1 and is_list(items) and length(items) in 1..100 ->
          decoded = Enum.map(items, &submission(config, p, if(is_map(&1), do: &1, else: %{})))

          valid = for {:ok, native} <- decoded, do: native

          accepted =
            case valid do
              [] ->
                []

              _ ->
                Loom.submit_many(config.instance, p.context, valid)
                |> elem(1)
                |> Map.fetch!(:runs)
            end

          {runs, []} =
            Enum.zip(items, decoded)
            |> Enum.map_reduce(accepted, fn
              {_, {:ok, _}}, [run | rest] ->
                {run, rest}

              {item, {:error, error}}, rest ->
                {%{command_id: item["command_id"], status: :rejected, error: error}, rest}
            end)

          {:ok, %{schema_version: 1, runs: runs}}

        _ ->
          {:error, %{code: :invalid_request}}
      end

    result(conn, reply)
  end

  # Workflows as MCP tools (Streamable HTTP; JSON responses, no server stream).
  defp dispatch(%{method: "POST", path_info: ["v1", "mcp"]} = conn, config, p, body) do
    session =
      case get_req_header(conn, "mcp-session-id") do
        [value] when byte_size(value) in 1..128 -> value
        _ -> nil
      end

    case Loom.Server.MCP.handle(config, p, session, body) do
      :notification ->
        send_resp(conn, 202, "")

      {:new_session, reply} ->
        conn
        |> put_resp_header(
          "mcp-session-id",
          Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
        )
        |> json(200, reply)

      reply ->
        json(conn, 200, reply)
    end
  end

  defp dispatch(%{method: "DELETE", path_info: ["v1", "mcp"]} = conn, _, _, _),
    do: send_resp(conn, 204, "")

  defp dispatch(%{method: "GET", path_info: ["v1", "mcp"]} = conn, _, _, _),
    do: send_resp(conn, 405, "")

  # A read token for one run, minted by a principal that can read it.
  defp dispatch(
         %{method: "POST", path_info: ["v1", "runs", id, "read-tokens"]} = conn,
         config,
         p,
         body
       ) do
    reply =
      with true <- config.read_tokens != nil || {:error, %{code: :read_tokens_not_configured}},
           :ok <- keys(body, [], ["ttl_seconds"]),
           {:ok, ttl} <- Loom.Server.ReadToken.ttl(body),
           {:ok, _} <- Loom.get(config.instance, p.context, id),
           {:ok, token, expires} <-
             Loom.Server.ReadToken.mint(config.read_tokens, p.context, [id], ttl) do
        {:ok, %{token: token, workflow_id: id, expires_at_unix_ms: expires}}
      else
        :error -> {:error, %{code: :invalid_request}}
        {:error, %{code: _}} = error -> error
        {:error, code} -> {:error, %{code: code}}
      end

    result(conn, reply)
  end

  defp dispatch(%{method: "POST", path_info: ["v1", "runs"]} = conn, config, p, body) do
    reply =
      with {:ok, native} <- submission(config, p, body),
           do: Loom.submit(config.instance, p.context, native)

    result(conn, reply)
  end

  defp dispatch(%{method: "GET", path_info: ["v1", "runs"]} = conn, config, p, _) do
    query(conn, :list, &Loom.list(config.instance, p.context, &1))
  end

  defp dispatch(%{method: "GET", path_info: ["v1", "runs", id]} = conn, config, p, _) do
    query(conn, :none, fn _ -> Loom.get(config.instance, p.context, id) end)
  end

  defp dispatch(%{method: "GET", path_info: ["v1", "runs", id, "stream"]} = conn, config, p, _) do
    query(
      conn,
      :stream,
      &Loom.stream(config.instance, p.context, id, &1),
      &stream_result/2
    )
  end

  defp dispatch(
         %{method: "GET", path_info: ["v1", "runs", id, "steps", step, "journal"]} = conn,
         config,
         p,
         _
       ) do
    query(conn, :none, fn _ -> Loom.journal(config.instance, p.context, id, step) end)
  end

  # Replay checking (loom_replay): a recorded step's envelope, then one journal
  # request of the code being checked, answered from what the run recorded.
  defp dispatch(
         %{method: "GET", path_info: ["v1", "runs", id, "steps", step, "replay"]} = conn,
         config,
         p,
         _
       ) do
    query(conn, :none, fn _ -> Loom.replay_step(config.instance, p.context, id, step) end)
  end

  defp dispatch(
         %{method: "POST", path_info: ["v1", "runs", id, "steps", step, "replay-check"]} = conn,
         config,
         p,
         body
       ) do
    reply =
      with {:ok, check} <- replay_check(body),
           do: Loom.replay_check(config.instance, p.context, id, step, check)

    result(conn, reply)
  end

  defp dispatch(%{method: "GET", path_info: ["v1", "runs", id, "attempts"]} = conn, config, p, _) do
    query(conn, :attempts, &Loom.attempts(config.instance, p.context, id, &1))
  end

  defp dispatch(
         %{method: "GET", path_info: ["v1", "runs", id, "steps", step, "attempts", attempt]} =
           conn,
         config,
         p,
         _
       ) do
    query(conn, :none, fn _ -> Loom.attempt(config.instance, p.context, id, step, attempt) end)
  end

  defp dispatch(
         %{method: "GET", path_info: ["v1", "runs", id, "steps", step, "attempts", attempt, kind]} =
           conn,
         config,
         p,
         _
       )
       when kind in ["activity", "spans", "child-runs"] do
    query(
      conn,
      :evidence,
      fn options ->
        case kind do
          "activity" -> Loom.activity(config.instance, p.context, id, step, attempt, options)
          "spans" -> Loom.spans(config.instance, p.context, id, step, attempt, options)
          "child-runs" -> Loom.child_runs(config.instance, p.context, id, step, attempt, options)
        end
      end,
      if(kind == "activity", do: &activity_result/2, else: &result/2)
    )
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

        metadata = [
          "event: loom_page\ndata: ",
          Jason.encode!(json_value(Map.delete(page, :events))),
          "\n\n"
        ]

        conn
        |> put_resp_content_type("text/event-stream")
        |> send_resp(200, ["retry: 1000\n\n", frames, metadata, ": reconnect for more events\n\n"])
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

  defp dispatch(%{method: "GET", path_info: ["v1", resource]} = conn, config, p, _)
       when is_map_key(@discovery, resource) do
    {schema, function} = Map.fetch!(@discovery, resource)
    query(conn, schema, &apply(Loom, function, [config.instance, p.context, &1]))
  end

  defp dispatch(%{method: "POST", path_info: ["v1", "runs", id, action]} = conn, config, p, body)
       when is_map_key(@recovery, action) do
    function = Map.fetch!(@recovery, action)

    command(
      conn,
      body,
      function,
      %{workflow_id: id},
      &apply(Loom, function, [config.instance, p.context, &1])
    )
  end

  # Bulk action on the runs a search selects, and its preview (a read).
  defp dispatch(%{method: "POST", path_info: ["v1", "bulk", "select"]} = conn, config, p, body) do
    command(conn, body, :bulk_select, %{}, &Loom.bulk_select(config.instance, p.context, &1))
  end

  defp dispatch(%{method: "POST", path_info: ["v1", "bulk", "preview"]} = conn, config, p, body) do
    reply =
      with {:ok, query} <- Command.decode(body, :bulk_preview),
           do: Loom.bulk_preview(config.instance, p.context, query)

    result(conn, reply)
  end

  defp dispatch(%{method: "POST", path_info: ["v1", "bulk", action]} = conn, config, p, body)
       when action in ["cancel", "retry"] do
    function = if action == "cancel", do: :bulk_cancel, else: :bulk_retry
    command(conn, body, function, %{}, &apply(Loom, function, [config.instance, p.context, &1]))
  end

  defp dispatch(%{method: "GET", path_info: ["v1", "bulk-commands", id]} = conn, config, p, _) do
    query(conn, :none, fn _ -> Loom.bulk_result(config.instance, p.context, id) end)
  end

  defp dispatch(%{method: "POST", path_info: ["v1", "event-triggers"]} = conn, config, p, body) do
    reply =
      with {:ok, command} <- Command.decode(body, :create_event_trigger),
           {:ok, definition} <- Command.definition(config, p, command.workflow, command.version) do
        native = command |> Map.drop([:workflow, :version]) |> Map.put(:definition, definition)
        Loom.create_event_trigger(config.instance, p.context, native)
      end

    result(conn, reply)
  end

  defp dispatch(%{method: "GET", path_info: ["v1", "event-triggers"]} = conn, config, p, _) do
    query(conn, :none, fn _ -> Loom.event_triggers(config.instance, p.context) end)
  end

  defp dispatch(%{method: "GET", path_info: ["v1", "event-triggers", id]} = conn, config, p, _) do
    query(conn, :none, fn _ -> Loom.event_trigger(config.instance, p.context, id) end)
  end

  defp dispatch(
         %{method: "POST", path_info: ["v1", "event-triggers", id, "set"]} = conn,
         config,
         p,
         body
       ) do
    command(
      conn,
      body,
      :set_event_trigger,
      %{trigger_id: id},
      &Loom.set_event_trigger(config.instance, p.context, &1)
    )
  end

  defp dispatch(
         %{method: "POST", path_info: ["v1", "runs", id, "requests"]} = conn,
         config,
         p,
         body
       ) do
    command(
      conn,
      body,
      :workflow_request,
      %{workflow_id: id},
      &Loom.send_request(config.instance, p.context, &1)
    )
  end

  defp dispatch(%{method: "POST", path_info: ["v1", "events"]} = conn, config, p, body) do
    command(conn, body, :publish_event, %{}, &Loom.publish_event(config.instance, p.context, &1))
  end

  defp dispatch(%{method: "POST", path_info: ["v1", "schedules"]} = conn, config, p, body) do
    reply =
      with {:ok, command} <- Command.decode(body, :create_schedule),
           {:ok, definition} <- Command.definition(config, p, command.workflow, command.version) do
        native = command |> Map.drop([:workflow, :version]) |> Map.put(:definition, definition)
        Loom.create_schedule(config.instance, p.context, native)
      end

    result(conn, reply)
  end

  defp dispatch(
         %{method: "GET", path_info: ["v1", "definitions", name, "pause"]} = conn,
         config,
         p,
         _
       ) do
    query(conn, :none, fn _ ->
      with :ok <- Access.check(p, :definition_pause),
           do: Loom.definition_pause(config.instance, p.context, name)
    end)
  end

  defp dispatch(
         %{method: "POST", path_info: ["v1", "step-cache", "clear"]} = conn,
         config,
         p,
         body
       ) do
    case Access.check(p, :clear_step_cache) do
      :ok ->
        command(conn, body, :clear_step_cache, %{}, fn command ->
          Loom.clear_step_cache(config.instance, p.context, command.namespace)
        end)

      error ->
        result(conn, error)
    end
  end

  # Keyed durable state (agent memory): one key of a named store in the caller's scope.
  # Average run scores per workflow, worker build and score name (loom_score).
  defp dispatch(%{method: "GET", path_info: ["v1", "scores"]} = conn, config, p, _) do
    query(conn, :scores, fn options ->
      with :ok <- Access.check(p, :score_summary),
           do: Loom.score_summary(config.instance, p.context, options)
    end)
  end

  defp dispatch(%{method: "GET", path_info: ["v1", "memory", store]} = conn, config, p, _) do
    query(conn, :memory, fn options ->
      with :ok <- Access.check(p, :list_memory),
           do: Loom.list_memory(config.instance, p.context, store, options)
    end)
  end

  defp dispatch(%{method: "GET", path_info: ["v1", "memory", store, key]} = conn, config, p, _) do
    query(conn, :none, fn _ ->
      with :ok <- Access.check(p, :get_memory),
           do: Loom.get_memory(config.instance, p.context, store, key)
    end)
  end

  defp dispatch(
         %{method: "POST", path_info: ["v1", "memory", store, key]} = conn,
         config,
         p,
         body
       ) do
    case Access.check(p, :put_memory) do
      :ok ->
        command(conn, body, :put_memory, %{}, fn command ->
          Loom.put_memory(
            config.instance,
            p.context,
            store,
            key,
            command.value,
            Map.take(command, [:expected_revision, :ttl_ms]) |> Keyword.new()
          )
        end)

      error ->
        result(conn, error)
    end
  end

  defp dispatch(
         %{method: "POST", path_info: ["v1", "memory", store, key, "delete"]} = conn,
         config,
         p,
         body
       ) do
    case Access.check(p, :delete_memory) do
      :ok ->
        command(conn, body, :delete_memory, %{}, fn command ->
          Loom.delete_memory(
            config.instance,
            p.context,
            store,
            key,
            Map.take(command, [:expected_revision]) |> Keyword.new()
          )
        end)

      error ->
        result(conn, error)
    end
  end

  defp dispatch(%{method: "POST", path_info: ["v1", "rate-limits"]} = conn, config, p, body) do
    case Access.check(p, :set_rate_limit) do
      :ok ->
        command(
          conn,
          body,
          :set_rate_limit,
          %{},
          &Loom.set_rate_limit(config.instance, p.context, &1)
        )

      error ->
        result(conn, error)
    end
  end

  # Bad-deploy recovery: rewind runs a bad worker build ran; progress is a bulk command.
  defp dispatch(
         %{method: "POST", path_info: ["v1", "admin", "worker-build", "recover"]} = conn,
         config,
         p,
         body
       ) do
    case Access.check(p, :recover_build) do
      :ok ->
        command(
          conn,
          body,
          :recover_build,
          %{},
          &Loom.recover_build(config.instance, p.context, &1)
        )

      error ->
        result(conn, error)
    end
  end

  defp dispatch(%{method: "POST", path_info: ["v1", "circuit-breakers"]} = conn, config, p, body) do
    case Access.check(p, :set_circuit_breaker) do
      :ok ->
        command(
          conn,
          body,
          :set_circuit_breaker,
          %{},
          &Loom.set_circuit_breaker(config.instance, p.context, &1)
        )

      error ->
        result(conn, error)
    end
  end

  defp dispatch(
         %{method: "GET", path_info: ["v1", "circuit-breakers", "commands", id]} = conn,
         config,
         p,
         _
       ) do
    query(conn, :none, fn _ ->
      with :ok <- Access.check(p, :circuit_breaker_result),
           do: Loom.circuit_breaker_result(config.instance, p.context, id)
    end)
  end

  defp dispatch(
         %{method: "GET", path_info: ["v1", "rate-limits", "commands", id]} = conn,
         config,
         p,
         _
       ) do
    query(conn, :none, fn _ ->
      with :ok <- Access.check(p, :rate_limit_result),
           do: Loom.rate_limit_result(config.instance, p.context, id)
    end)
  end

  defp dispatch(
         %{method: "POST", path_info: ["v1", "definitions", name, "pause"]} = conn,
         config,
         p,
         body
       ) do
    case Access.check(p, :set_definition_pause) do
      :ok ->
        command(
          conn,
          body,
          :set_definition_pause,
          %{name: name},
          &Loom.set_definition_pause(config.instance, p.context, &1)
        )

      error ->
        result(conn, error)
    end
  end

  defp dispatch(
         %{method: "POST", path_info: ["v1", "schedules", id, action]} = conn,
         config,
         p,
         body
       )
       when action in ["set", "trigger", "backfill"] do
    function =
      %{"set" => :set_schedule, "trigger" => :trigger_schedule, "backfill" => :backfill_schedule}[
        action
      ]

    command(
      conn,
      body,
      function,
      %{schedule_id: id},
      &apply(Loom, function, [config.instance, p.context, &1])
    )
  end

  defp dispatch(%{method: "GET", path_info: ["v1", "schedules"]} = conn, config, p, _) do
    query(conn, :schedules, &Loom.schedules(config.instance, p.context, &1))
  end

  defp dispatch(%{method: "GET", path_info: ["v1", "schedules", id]} = conn, config, p, _) do
    query(conn, :none, fn _ -> Loom.schedule(config.instance, p.context, id) end)
  end

  defp dispatch(
         %{method: "GET", path_info: ["v1", "schedules", id, "history"]} = conn,
         config,
         p,
         _
       ) do
    query(conn, :schedule_history, &Loom.schedule_history(config.instance, p.context, id, &1))
  end

  defp dispatch(%{method: "GET", path_info: ["v1", "schedule-commands", id]} = conn, config, p, _) do
    query(conn, :none, fn _ -> Loom.schedule_result(config.instance, p.context, id) end)
  end

  defp dispatch(conn, _, _, _), do: error(conn, :not_found)

  # Corrected step inputs for a rewind: `[{"step_id", "input"}]`; the engine checks bounds.
  defp step_inputs(nil), do: {:ok, nil}

  defp step_inputs(values) when is_list(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case Command.object(value, [:step_id, {:input, :json}]) do
        {:ok, item} -> {:cont, {:ok, [item | acc]}}
        _ -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      :error -> :error
    end
  end

  defp step_inputs(_), do: :error

  defp command(conn, body, schema, identity, callback) do
    reply =
      with {:ok, command} <- Command.decode(body, schema),
           do: callback.(Map.merge(command, identity))

    result(conn, reply)
  end

  defp definition_digest(%{"expected_definition_digest" => digest}, definition) do
    cond do
      not is_binary(digest) -> {:error, %{code: :invalid_request}}
      not Regex.match?(~r/\A[0-9a-f]{64}\z/, digest) -> {:error, %{code: :invalid_request}}
      Loom.Workflow.digest(definition) == {:ok, digest} -> :ok
      true -> {:error, %{code: :definition_version_conflict}}
    end
  end

  defp definition_digest(_, _), do: :ok

  defp submission(config, p, body) do
    with :ok <-
           keys(body, ~w(command_id workflow version host_run_id input), [
             "session",
             "expected_definition_digest",
             "priority",
             "tags",
             "ttl_ms",
             "idempotency_window_ms",
             "start_at_unix_ms",
             "delay_ms",
             "breakpoints"
           ]),
         {:ok, definition} <-
           Loom.Server.Catalogue.fetch(config, p, {body["workflow"], body["version"]}),
         :ok <- definition_digest(body, definition),
         {:ok, input} <- Command.input(body["input"]),
         {:ok, session} <- session(body),
         {:ok, priority} <- priority(body),
         {:ok, tags} <- tags(body),
         {:ok, ttl} <- ttl(body),
         {:ok, window} <- window(body),
         {:ok, delay} <- delay(body),
         {:ok, breakpoints} <- breakpoints(body) do
      command =
        Loom.Workflow.submission(
          definition,
          body["command_id"],
          body["host_run_id"],
          input,
          priority ++ tags ++ ttl ++ window ++ delay ++ breakpoints
        )

      command = if session, do: Map.put(command, :session, session), else: command
      {:ok, command}
    else
      false -> {:error, %{code: :forbidden}}
      :error -> {:error, %{code: :unknown_workflow}}
      {:error, %{code: _}} = error -> error
      {:error, code} -> {:error, %{code: code}}
    end
  end

  # Where the run pauses by itself (loom_breakpoint).
  defp breakpoints(%{"breakpoints" => list}) do
    case Command.object(%{"breakpoints" => list}, [
           {:breakpoints, {:objects, [:step_id, {:key_prefix, :optional}], 0, 16}}
         ]) do
      {:ok, %{breakpoints: bps}} -> {:ok, [breakpoints: bps]}
      _ -> {:error, :invalid_request}
    end
  end

  defp breakpoints(_), do: {:ok, []}

  defp priority(%{"priority" => p}) when p in ~w(low normal high critical),
    do: {:ok, [priority: String.to_existing_atom(p)]}

  defp priority(%{"priority" => _}), do: {:error, :invalid_request}
  defp priority(_), do: {:ok, []}

  defp tags(%{"tags" => tags}) when is_list(tags) and length(tags) in 1..16 do
    if Enum.all?(tags, &(is_binary(&1) and byte_size(&1) <= 64 and String.valid?(&1))),
      do: {:ok, [tags: tags]},
      else: {:error, :invalid_request}
  end

  defp tags(%{"tags" => _}), do: {:error, :invalid_request}
  defp tags(_), do: {:ok, []}

  defp ttl(%{"ttl_ms" => ms}) when is_integer(ms) and ms in 1000..2_592_000_000,
    do: {:ok, [ttl_ms: ms]}

  defp ttl(%{"ttl_ms" => _}), do: {:error, :invalid_request}
  defp ttl(_), do: {:ok, []}

  defp window(%{"idempotency_window_ms" => ms})
       when is_integer(ms) and ms in 1000..31_536_000_000,
       do: {:ok, [idempotency_window_ms: ms]}

  defp window(%{"idempotency_window_ms" => _}), do: {:error, :invalid_request}
  defp window(_), do: {:ok, []}

  # A later start; the engine checks bounds and that only one is given.
  defp delay(body) do
    Enum.reduce_while([start_at_unix_ms: "start_at_unix_ms", delay_ms: "delay_ms"], {:ok, []}, fn
      {key, name}, {:ok, acc} ->
        case Map.fetch(body, name) do
          {:ok, ms} when is_integer(ms) -> {:cont, {:ok, [{key, ms} | acc]}}
          {:ok, _} -> {:halt, {:error, :invalid_request}}
          :error -> {:cont, {:ok, acc}}
        end
    end)
  end

  defp session(%{"session" => value}), do: Command.object(value, [:namespace, :id])
  defp session(_), do: {:ok, nil}

  defp query(conn, schema, callback, render \\ &result/2) do
    with {:ok, options} <- Query.decode(conn.query_string, schema) do
      render.(conn, callback.(options))
    else
      {:error, %{code: code} = detail} -> error(conn, code, detail)
    end
  end

  defp decision(%{"decision" => "approve"} = body),
    do: {:ok, %{body | "decision" => :approve}}

  defp decision(%{"decision" => "reject"} = body),
    do: {:ok, %{body | "decision" => :reject}}

  defp decision(%{"decision" => _}), do: {:error, :invalid_request}
  defp decision(body), do: {:ok, body}

  defp keys(body, expected, optional \\ []) do
    if Map.keys(body) -- (expected ++ optional) == [] and expected -- Map.keys(body) == [],
      do: :ok,
      else: {:error, :invalid_request}
  end

  defp event_options(conn) do
    with {:ok, options} <- Query.decode(conn.query_string, :events) do
      case get_req_header(conn, "last-event-id") do
        [] ->
          {:ok, options}

        [raw] when byte_size(raw) <= 16 ->
          case Query.sequence(raw) do
            {:ok, cursor} -> {:ok, Keyword.put(options, :after_sequence, cursor)}
            :error -> {:error, :invalid_request}
          end

        _ ->
          {:error, :invalid_request}
      end
    end
  end

  defp result(conn, {:ok, value}), do: json(conn, 200, value)
  defp result(conn, {:error, %{code: code} = detail}), do: error(conn, code, detail)

  defp activity_result(conn, {:ok, page}) do
    if "text/event-stream" in get_req_header(conn, "accept") do
      conn
      |> put_resp_content_type("text/event-stream")
      |> send_resp(200, [
        "event: loom_activity_page\ndata: ",
        Jason.encode!(json_value(page)),
        "\n\n"
      ])
    else
      result(conn, {:ok, page})
    end
  end

  defp activity_result(conn, error), do: result(conn, error)

  # SSE pages carry each entry's sequence as its id, so EventSource-style clients
  # resume with Last-Event-ID semantics by passing it as `after`.
  defp stream_result(conn, {:ok, page}) do
    if "text/event-stream" in get_req_header(conn, "accept") do
      frames =
        Enum.map(page.entries, fn entry ->
          [
            "id: ",
            to_string(entry.sequence),
            "\nevent: ",
            entry.channel,
            "\ndata: ",
            Jason.encode!(json_value(entry)),
            "\n\n"
          ]
        end)

      metadata = [
        "event: loom_stream_page\ndata: ",
        Jason.encode!(json_value(Map.delete(page, :entries))),
        "\n\n"
      ]

      conn
      |> put_resp_content_type("text/event-stream")
      |> send_resp(200, ["retry: 1000\n\n", frames, metadata])
    else
      result(conn, {:ok, page})
    end
  end

  defp stream_result(conn, error), do: result(conn, error)

  defp error(conn, code, detail \\ %{}) do
    status =
      case code do
        code when code in [:request_timeout, :query_timeout] ->
          504

        code
        when code in [:unauthorized, :webhook_signature_invalid, :webhook_timestamp_expired] ->
          401

        :forbidden ->
          403

        :not_found ->
          404

        :unknown_workflow ->
          404

        :waitpoint_not_found ->
          404

        :unknown_query ->
          404

        :request_too_large ->
          413

        :unsupported_media_type ->
          415

        code when code in [:pool_waiting, :quota_exceeded, :rate_limited] ->
          429

        :unavailable ->
          503

        code
        when code in [
               :archived,
               :archive_ineligible,
               :namespace_retired,
               :namespace_open,
               :service_draining,
               :recovery_settled,
               :invalid_recovery_evidence,
               :retired_call,
               :archive_unsettled,
               :archive_not_verified,
               :archive_corrupt,
               :import_conflict,
               :recovery_required,
               :recovery_unresolved,
               :recovery_restart_required,
               :runtime_conflict,
               :schedule_overlap,
               :definition_paused,
               :deployment_refused,
               :circuit_open,
               :bad_build_is_current,
               :bad_build_is_ramping,
               :current_build_required,
               :run_paused,
               :run_not_paused,
               :reserved_signal,
               :flow_limit_reached,
               :flow_queue_full,
               :flow_backlog_full,
               :placement_mismatch,
               :attempt_not_started,
               :request_not_accepted,
               :claim_conflict,
               :stale_sequence,
               :lease_expired,
               :idempotency_conflict,
               :inbox_full,
               :request_queue_full,
               :metadata_limit_reached,
               :inbox_in_use,
               :query_unavailable,
               :run_not_finished,
               :rewind_repeats_uncertain_effect,
               :step_still_running,
               :query_limit_reached,
               :definition_version_conflict,
               :command_conflict,
               :stale_revision,
               :wait_closed,
               :memory_store_full,
               :cursor_expired,
               :cursor_ahead,
               :stale_cursor
             ] ->
          409

        _ ->
          422
      end

    conn =
      if code == :unauthorized,
        do: put_resp_header(conn, "www-authenticate", "Bearer"),
        else: conn

    # These public cursor bounds let clients recover a snapshot after retention.
    # Do not serialize arbitrary exception terms or host policy details.
    public =
      Map.take(detail, [
        :oldest_cursor,
        :latest_cursor,
        :steps,
        :retry_after_ms,
        # A refused signal: whether to try again, without reading the run.
        :run_status,
        :revision,
        :step_status
      ])
      |> Map.put(:code, code)
      |> then(
        &if(code == :deployment_refused, do: Map.put(&1, :problems, detail.problems), else: &1)
      )

    conn =
      case detail do
        %{retry_after_ms: ms} when is_integer(ms) ->
          put_resp_header(conn, "retry-after", Integer.to_string(max(1, div(ms + 999, 1000))))

        _ ->
          conn
      end

    public = validation_detail(public, detail)
    json(conn, status, %{schema_version: 1, error: public})
  end

  # Native validators can return structured terms containing input. Only project
  # bounded schema paths and scalar reason codes, never arbitrary diagnostic terms.
  defp validation_detail(public, %{path: path, reason: reason})
       when is_list(path) and length(path) <= 32 and is_atom(reason) do
    if Enum.all?(path, fn
         key when is_atom(key) -> true
         index when is_integer(index) -> index >= 0
         key when is_binary(key) -> byte_size(key) <= 256 and String.valid?(key)
         _ -> false
       end), do: Map.merge(public, %{path: path, reason: reason}), else: public
  end

  defp validation_detail(public, _), do: public

  defp skip do
    case Loom.Clock.skip() do
      {:ok, :none} -> {:ok, Map.put(Loom.Clock.status(), :skipped, false)}
      {:ok, _} -> {:ok, Map.put(Loom.Clock.status(), :skipped, true)}
      {:error, code} -> {:error, %{code: code}}
    end
  end

  defp replay_check(%{"requested" => keys} = body)
       when is_list(keys) and length(keys) <= 512 do
    with true <- Enum.all?(keys, &(is_binary(&1) and byte_size(&1) in 1..256)) do
      case Map.delete(body, "requested") do
        %{"done" => true} = done when map_size(done) == 1 ->
          {:ok, %{requested: keys, done: true}}

        %{"request" => request} = rest when map_size(rest) == 1 and is_map(request) ->
          case Loom.Server.Workers.journal_request(request) do
            {:ok, native} -> {:ok, %{requested: keys, request: native}}
            _ -> {:error, %{code: :invalid_request}}
          end

        _ ->
          {:error, %{code: :invalid_request}}
      end
    else
      _ -> {:error, %{code: :invalid_request}}
    end
  end

  defp replay_check(_), do: {:error, %{code: :invalid_request}}

  defp json(conn, status, value) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(json_value(value)))
  end

  @doc false
  # Native protocol nulls must remain JSON null, including inside projections.
  def json_value(:null), do: nil

  def json_value(value) when is_map(value),
    do: Map.new(value, fn {k, v} -> {k, json_value(v)} end)

  def json_value(value) when is_list(value), do: Enum.map(value, &json_value/1)
  def json_value(value), do: value
end
