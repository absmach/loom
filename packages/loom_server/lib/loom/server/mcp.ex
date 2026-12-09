# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.MCP do
  @moduledoc """
  Workflows as MCP tools: `POST /v1/mcp` speaks the Model Context Protocol
  (Streamable HTTP, JSON responses) for the authenticated credential.

  Every workflow the credential may submit is one tool, named after the workflow
  (with `_v<version>` when it has several versions), described by the definition's
  `description` and typed by its `input_schema`. Calling it starts a run and
  waits up to 20 seconds for it to finish: the result
  carries `workflow_id`, `status` and the final steps' `output`. A run still going
  returns its status, and the `loom_get_run` tool reads (and waits for) it later,
  so long work never blocks the agent. Run identities derive from the MCP session
  and request ID, so a retried request does not start a second run.

  On a server that takes deployments there are also tools to write, deploy and run
  workflows: `Loom.Server.MCP.Authoring`.

  Submission is the normal one: native authorization, input validation against
  `input_schema` (reported as a tool error the model can correct), flow control
  and limits all apply.
  """

  alias Loom.Server.MCP.Authoring

  @versions ~w(2025-11-25 2025-06-18 2025-03-26)
  @wait_ms 20_000
  @max_wait_ms 25_000
  @page 50

  @doc false
  def handle(config, principal, session, %{"jsonrpc" => "2.0", "method" => method} = request) do
    params = Map.get(request, "params", %{})

    case {Map.fetch(request, "id"), method} do
      {:error, _} ->
        :notification

      {{:ok, id}, "initialize"} ->
        version =
          if params["protocolVersion"] in @versions,
            do: params["protocolVersion"],
            else: hd(@versions)

        {:new_session,
         reply(id, %{
           protocolVersion: version,
           capabilities: %{tools: %{listChanged: false}},
           serverInfo: %{name: "loom", version: "1"},
           instructions:
             "Each tool starts a durable Loom workflow run. If a result says the run is still running, " <>
               "call loom_get_run with its workflow_id to wait for it."
         })}

      {{:ok, id}, "ping"} ->
        reply(id, %{})

      {{:ok, id}, "tools/list"} ->
        list(config, principal, id, params)

      {{:ok, id}, "tools/call"} ->
        call(config, principal, session, id, params)

      {{:ok, id}, _} ->
        error(id, -32601, "method not found")
    end
  end

  def handle(_, _, _, request), do: error(Map.get(request, "id"), -32600, "invalid request")

  defp list(config, principal, id, params) do
    tools =
      [get_run_tool() | Authoring.tools(config, principal)] ++
        Enum.map(workflows(config, principal), &tool/1)

    offset = cursor(params["cursor"])
    page = Enum.slice(tools, offset, @page)

    next =
      if offset + @page < length(tools),
        do: %{nextCursor: Integer.to_string(offset + @page)},
        else: %{}

    reply(id, Map.merge(%{tools: Enum.map(page, &Map.delete(&1, :workflow))}, next))
  end

  defp cursor(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> n
      _ -> 0
    end
  end

  defp cursor(_), do: 0

  # The credential's workflows, with stable tool names.
  defp workflows(config, principal) do
    known = Loom.Server.Catalogue.all(config, principal)
    counts = Enum.frequencies_by(known, fn {{name, _}, _} -> name end)

    Enum.map(known, fn {{name, version} = key, definition} ->
      base = sanitize(name)
      tool = if counts[name] > 1, do: "#{base}_v#{sanitize(version)}", else: base
      {String.slice(tool, 0, 64), key, definition}
    end)
  end

  defp sanitize(text), do: String.replace(text, ~r/[^A-Za-z0-9_-]/, "_")

  defp tool({name, {workflow, version}, definition}) do
    %{
      name: name,
      title: workflow,
      description:
        Map.get(definition, :description) ||
          "Start a run of the #{workflow} workflow (version #{version}) and return its output.",
      inputSchema:
        Map.get(definition, :input_schema) ||
          %{"type" => "object", "additionalProperties" => true},
      annotations: %{readOnlyHint: false, openWorldHint: true},
      workflow: {workflow, version}
    }
  end

  defp get_run_tool do
    %{
      name: "loom_get_run",
      title: "Get a Loom run",
      description:
        "Read a run started by one of these tools: its status and, once finished, its output. " <>
          "Waits up to wait_seconds (default 20) for it to finish.",
      inputSchema: %{
        "type" => "object",
        "properties" => %{
          "workflow_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 256},
          "wait_seconds" => %{"type" => "integer", "minimum" => 0, "maximum" => 25}
        },
        "required" => ["workflow_id"],
        "additionalProperties" => false
      },
      annotations: %{readOnlyHint: true}
    }
  end

  defp call(config, principal, _session, id, %{"name" => "loom_get_run"} = params) do
    args = Map.get(params, "arguments", %{})

    case args do
      %{"workflow_id" => run} when is_binary(run) ->
        reply(id, outcome(config, principal, run, wait(args)))

      _ ->
        reply(id, tool_error("loom_get_run needs a workflow_id"))
    end
  end

  defp call(config, principal, session, id, %{"name" => name} = params) do
    args = Map.get(params, "arguments", %{})

    cond do
      Authoring.tool?(config, name) ->
        case is_map(args) && Authoring.call(config, principal, name, args) do
          {:run, key, input} ->
            case Loom.Server.Catalogue.fetch(config, principal, key) do
              {:ok, definition} -> start(config, principal, session, id, name, definition, input)
              {:error, code} -> reply(id, tool_error(explain(code, %{})))
            end

          {:ok, value} ->
            value = Loom.Server.Router.json_value(value)
            text = %{type: "text", text: Jason.encode!(value)}
            reply(id, %{content: [text], structuredContent: value, isError: false})

          {:error, detail} ->
            reply(id, tool_error(explain(detail.code, detail)))

          false ->
            reply(id, tool_error("the arguments must be an object"))
        end

      found = Enum.find(workflows(config, principal), fn {tool, _, _} -> tool == name end) ->
        start(config, principal, session, id, name, elem(found, 2), args)

      true ->
        error(id, -32602, "unknown tool #{name}")
    end
  end

  defp call(_, _, _, id, _), do: error(id, -32602, "tools/call needs a tool name")

  defp start(config, principal, session, id, name, definition, input) do
    command_id = command_id(principal, session, id, name)

    with {:ok, native} <- Loom.Server.Command.input(input),
         command = Loom.Workflow.submission(definition, command_id, command_id, native),
         {:ok, %{workflow_id: run}} <- Loom.submit(config.instance, principal.context, command) do
      reply(id, outcome(config, principal, run, @wait_ms))
    else
      {:error, %{code: code} = detail} -> reply(id, tool_error(explain(code, detail)))
      _ -> reply(id, tool_error("the arguments are not valid JSON input"))
    end
  end

  defp wait(%{"wait_seconds" => s}) when is_integer(s) and s >= 0, do: min(s * 1000, @max_wait_ms)
  defp wait(_), do: @wait_ms

  # A retried request (same session and request ID) reaches the same run; without
  # a session every request starts its own.
  defp command_id(principal, session, id, tool) do
    salt = session || Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    digest =
      :crypto.hash(:sha256, :erlang.term_to_binary({principal.context.actor.id, salt, id, tool}))

    "mcp-" <> String.slice(Base.encode16(digest, case: :lower), 0, 40)
  end

  defp outcome(config, principal, run, wait_ms) do
    deadline = System.monotonic_time(:millisecond) + wait_ms

    case await(config, principal, run, deadline) do
      {:ok, snapshot} -> result(snapshot)
      {:error, %{code: code} = detail} -> tool_error(explain(code, detail))
    end
  end

  defp await(config, principal, run, deadline) do
    case Loom.get(config.instance, principal.context, run) do
      {:ok, %{status: status} = snapshot}
      when status in [:completed, :failed, :cancelled, :rejected, :suspended] ->
        {:ok, snapshot}

      {:ok, snapshot} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:ok, snapshot}
        else
          Process.sleep(100)
          await(config, principal, run, deadline)
        end

      error ->
        error
    end
  end

  defp result(snapshot) do
    output = final_output(snapshot)

    structured = %{
      workflow_id: snapshot.workflow_id,
      status: snapshot.status,
      output: output
    }

    text =
      case snapshot.status do
        :completed ->
          Jason.encode!(Loom.Server.Router.json_value(output))

        status when status in [:failed, :cancelled, :rejected, :suspended] ->
          "Run #{snapshot.workflow_id} ended #{status}: #{Jason.encode!(Loom.Server.Router.json_value(output))}"

        status ->
          "Run #{snapshot.workflow_id} is #{status}. Call loom_get_run with this workflow_id to wait for its result."
      end

    %{
      content: [%{type: "text", text: text}],
      structuredContent: Loom.Server.Router.json_value(structured),
      isError: snapshot.status in [:failed, :cancelled, :rejected, :suspended]
    }
  end

  # The outputs of the steps no other step depends on, by step ID.
  defp final_output(%{steps: steps}) do
    used = steps |> Enum.flat_map(& &1.dependencies) |> MapSet.new()

    for step <- steps,
        step.id not in used,
        into: %{},
        do: {step.id, Map.get(step, :output, :null)}
  end

  defp explain(:invalid_input, detail),
    do:
      "Invalid input at #{inspect(Map.get(detail, :path, []))}: #{inspect(Map.get(detail, :reason))}"

  # Every problem, so the model can correct them in one go.
  defp explain(:deployment_refused, %{problems: problems}),
    do:
      "Nothing was deployed. Correct these problems: " <>
        Jason.encode!(Loom.Server.Router.json_value(problems))

  defp explain(:unknown_workflow, _),
    do: "There is no active workflow with this name and version."

  defp explain(code, _), do: "Loom refused the request: #{code}"

  defp tool_error(text), do: %{content: [%{type: "text", text: text}], isError: true}

  defp reply(id, result), do: %{jsonrpc: "2.0", id: id, result: result}

  defp error(id, code, message),
    do: %{jsonrpc: "2.0", id: id, error: %{code: code, message: message}}
end
