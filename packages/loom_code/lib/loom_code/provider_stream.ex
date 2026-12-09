# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.ProviderStream do
  @moduledoc false

  # Public lifecycle labels, bounded model identities and numeric usage are
  # allowlisted. Text, arguments, paths, request/session IDs, reasoning and provider
  # errors are not copied. Reported evidence never establishes a charge.
  def details(type, provider, doc \\ nil) do
    category =
      cond do
        String.starts_with?(type, "agent.") ->
          "agent"

        String.starts_with?(type, "tool.") or type == "step.completed:tool" ->
          "tool"

        String.contains?(type, [
          ":command_execution",
          ":mcp_tool_call",
          ":file_change",
          ":web_search"
        ]) ->
          "tool"

        String.starts_with?(type, ["turn.", "message.", "step."]) or
            String.contains?(type, ":agent_message") ->
          "model"

        true ->
          nil
      end

    status =
      cond do
        String.contains?(type, ".failed") -> "failed"
        String.contains?(type, ".cancelled") -> "cancelled"
        String.contains?(type, ".completed") -> "completed"
        String.contains?(type, ".started") -> "started"
        true -> nil
      end

    if category && status do
      detail = %{"schema_version" => 1, "category" => category, "status" => status}

      case usage(provider, doc) do
        nil -> detail
        usage -> Map.put(detail, "usage", usage)
      end
    end
  end

  defp usage(:codex, %{"type" => "turn.completed", "usage" => usage}) when is_map(usage) do
    counts =
      for key <- ~w(input_tokens cached_input_tokens output_tokens reasoning_output_tokens),
          value = usage[key],
          is_integer(value) and value >= 0 and value <= 9_007_199_254_740_991,
          into: %{},
          do: {key, value}

    if map_size(counts) > 0, do: Map.put(counts, "scope", "turn")
  end

  # The top-level `usage` excludes subagents. Only the result's modelUsage map
  # covers the invocation; assistant-message usage and cost estimates are ignored.
  # Crash results may contain synthetic zero totals, so they stay unknown.
  defp usage(:claude, %{"type" => "result", "subtype" => subtype} = doc)
       when subtype in ["success", "error_max_turns", "error_max_budget_usd"] do
    models = doc["modelUsage"]

    if doc["parent_tool_use_id"] in [nil, :null] and is_map(models) and map_size(models) in 1..64 and
         Enum.all?(Map.values(models), &is_map/1) do
      fields = [
        {"input_tokens", ["inputTokens", "cacheReadInputTokens", "cacheCreationInputTokens"]},
        {"cached_input_tokens", ["cacheReadInputTokens"]},
        {"cache_creation_input_tokens", ["cacheCreationInputTokens"]},
        {"output_tokens", ["outputTokens"]}
      ]

      counts =
        for {name, keys} <- fields,
            value = model_sum(models, keys),
            is_integer(value),
            into: %{},
            do: {name, value}

      if map_size(counts) > 0, do: Map.put(counts, "scope", "invocation")
    end
  end

  # OpenCode normalizes input to exclude cache reads/writes. Its CLI emits the
  # active session's step parts, not a complete invocation/subagent usage report.
  defp usage(:opencode, %{
         "type" => "step_finish",
         "part" => %{"type" => "step-finish", "tokens" => tokens}
       })
       when is_map(tokens) do
    cache = if is_map(tokens["cache"]), do: tokens["cache"], else: %{}

    counts =
      for {name, value} <- [
            {"input_tokens", token_sum([tokens["input"], cache["read"], cache["write"]])},
            {"cached_input_tokens", cache["read"]},
            {"cache_creation_input_tokens", cache["write"]},
            {"output_tokens", tokens["output"]},
            {"reasoning_output_tokens", tokens["reasoning"]}
          ],
          token?(value),
          into: %{},
          do: {name, value}

    if map_size(counts) > 0, do: Map.put(counts, "scope", "step")
  end

  defp usage(_, _), do: nil

  defp token?(value),
    do: is_integer(value) and value >= 0 and value <= 9_007_199_254_740_991

  defp token_sum(values) do
    if Enum.all?(values, &token?/1) do
      sum = Enum.sum(values)
      if token?(sum), do: sum
    end
  end

  defp model_sum(models, keys) do
    values = for model <- Map.values(models), key <- keys, do: model[key]

    if Enum.all?(values, &(is_integer(&1) and &1 >= 0 and &1 <= 9_007_199_254_740_991)) do
      sum = Enum.sum(values)
      if sum <= 9_007_199_254_740_991, do: sum
    end
  end

  # Result model identities describe the invocation, including subagents. Never
  # substitute the configured alias or assign aggregate tokens to just one model.
  def attribution(:claude, %{"type" => "result", "subtype" => subtype} = doc)
      when subtype in ["success", "error_max_turns", "error_max_budget_usd"] do
    models = doc["modelUsage"]

    if doc["parent_tool_use_id"] in [nil, :null] and is_map(models) and map_size(models) in 1..8 and
         Enum.all?(models, fn {name, usage} -> model_name?(name) and is_map(usage) end) do
      attribution = %{
        "schema_version" => 1,
        "scope" => "invocation",
        "models" => Enum.sort(Map.keys(models))
      }

      if IO.iodata_length(:json.encode(attribution)) <= 2048, do: attribution
    end
  end

  def attribution(_, _), do: nil

  defp model_name?(name) when is_binary(name) and byte_size(name) in 1..160,
    do: String.valid?(name) and String.trim(name) != ""

  defp model_name?(_), do: false

  def event(provider, %{"type" => type})
      when provider in [:codex, :command] and
             type in ["thread.started", "turn.started", "turn.completed"],
      do: {type, :info}

  def event(provider, %{"type" => type})
      when provider in [:codex, :command] and type in ["turn.failed", "error"], do: {type, :error}

  def event(provider, %{
        "type" => "item.completed",
        "item" => %{"type" => item, "status" => "failed"}
      })
      when provider in [:codex, :command] and
             item in ["command_execution", "mcp_tool_call", "file_change", "web_search"],
      do: {"item.failed:" <> item, :warning}

  def event(provider, %{
        "type" => "item.completed",
        "item" => %{"type" => "command_execution", "exit_code" => code}
      })
      when provider in [:codex, :command] and is_integer(code) and code != 0,
      do: {"item.failed:command_execution", :warning}

  def event(provider, %{"type" => type, "item" => %{"type" => item}})
      when provider in [:codex, :command] and type in ["item.started", "item.completed"] and
             item in [
               "command_execution",
               "mcp_tool_call",
               "agent_message",
               "file_change",
               "web_search"
             ],
      do: {type <> ":" <> item, :info}

  def event(:claude, %{"type" => "system", "subtype" => "init"}), do: {"session.started", :info}

  def event(:claude, %{"type" => "assistant", "message" => %{"content" => blocks}})
      when is_list(blocks) do
    cond do
      Enum.any?(blocks, &match?(%{"type" => "tool_use"}, &1)) -> {"tool.started", :info}
      Enum.any?(blocks, &match?(%{"type" => "text"}, &1)) -> {"message.completed", :info}
      true -> nil
    end
  end

  def event(:claude, %{"type" => "user", "message" => %{"content" => blocks}})
      when is_list(blocks) do
    cond do
      Enum.any?(blocks, &match?(%{"type" => "tool_result", "is_error" => true}, &1)) ->
        {"tool.failed", :warning}

      Enum.any?(blocks, &match?(%{"type" => "tool_result"}, &1)) ->
        {"tool.completed", :info}

      true ->
        nil
    end
  end

  def event(:claude, %{"type" => "result"} = doc),
    do: if(failed?(:claude, doc), do: {"turn.failed", :error}, else: {"turn.completed", :info})

  def event(:opencode, %{"type" => "step_start"}), do: {"step.started", :info}
  def event(:opencode, %{"type" => "step_finish"}), do: {"step.completed", :info}

  def event(:opencode, %{"type" => "tool_use", "part" => %{"state" => %{"status" => "error"}}}),
    do: {"tool.failed", :warning}

  def event(:opencode, %{"type" => "tool_use", "part" => %{"state" => %{"status" => "completed"}}}),
      do: {"tool.completed", :info}

  def event(:opencode, %{"type" => "text"}), do: {"message.completed", :info}
  def event(:opencode, %{"type" => "error"}), do: {"turn.failed", :error}

  def event(:mistral, %{
        "type" => "message",
        "role" => "assistant",
        "generationStatus" => "completed"
      }),
      do: {"message.completed", :info}

  def event(:mistral, %{"type" => "effect", "state" => %{"status" => status}})
      when status in ["completed", "failed", "cancelled"],
      do: {"tool." <> status, if(status == "completed", do: :info, else: :warning)}

  def event(:antigravity, %{"event" => "init"}), do: {"session.started", :info}

  def event(:antigravity, %{
        "event" => "step_update",
        "step_update" => %{"state" => "DONE", "step_type" => type}
      })
      when type in ["agent_response", "tool"],
      do: {"step.completed:" <> type, :info}

  def event(:antigravity, %{"event" => "result", "result" => result}),
    do:
      if(failed?(:antigravity, %{"event" => "result", "result" => result}),
        do: {"turn.failed", :error},
        else: {"turn.completed", :info}
      )

  def event(_, _), do: nil

  # Final response selection is provider-specific. A tool output, reasoning item
  # or echoed user prompt containing valid task JSON is never a final response.
  def responses(:codex, %{
        "type" => "item.completed",
        "item" => %{"type" => "agent_message", "text" => text}
      }),
      do: [json(text)]

  def responses(:claude, %{"type" => "result", "structured_output" => result})
      when is_map(result), do: [result]

  def responses(:claude, %{"type" => "result", "result" => text}), do: [json(text)]
  def responses(:opencode, %{"type" => "text", "part" => %{"text" => text}}), do: [json(text)]

  def responses(:mistral, %{
        "type" => "message",
        "role" => "assistant",
        "generationStatus" => "completed",
        "content" => blocks
      })
      when is_list(blocks) do
    text =
      Enum.flat_map(blocks, fn
        %{"type" => "text", "text" => text} when is_binary(text) -> [text]
        _ -> []
      end)
      |> Enum.join("\n\n")

    [json(text)]
  end

  def responses(:antigravity, %{
        "event" => "result",
        "result" => %{"status" => "SUCCESS", "response" => text}
      }),
      do: [json(text)]

  # Custom commands retain the existing direct-JSON/wrapped-result contract.
  def responses(:command, %{"item" => %{"type" => "agent_message", "text" => text}}),
    do: [json(text)]

  def responses(:command, %{"result" => text}) when is_binary(text), do: [json(text)]
  def responses(:command, %{"response" => text}) when is_binary(text), do: [json(text)]
  def responses(:command, %{"type" => "text", "part" => %{"text" => text}}), do: [json(text)]
  def responses(:command, doc) when is_map(doc), do: [doc]
  def responses(_, _), do: []

  def failed?(:claude, %{"type" => "result"} = doc),
    do:
      doc["is_error"] == true or doc["subtype"] != "success" or
        doc["permission_denials"] not in [nil, []]

  def failed?(:antigravity, %{"event" => "result", "result" => result}),
    do: not match?(%{"status" => "SUCCESS"}, result)

  def failed?(_, _), do: false

  def complete?(:codex, docs), do: Enum.any?(docs, &match?(%{"type" => "turn.completed"}, &1))

  def complete?(:claude, docs),
    do: Enum.any?(docs, &match?(%{"type" => "result", "subtype" => "success"}, &1))

  def complete?(:opencode, docs),
    do: Enum.any?(docs, &match?(%{"type" => "step_finish", "part" => %{"reason" => "stop"}}, &1))

  def complete?(_, _), do: true

  defp json(text) when is_binary(text) do
    :json.decode(text)
  rescue
    _ -> nil
  end

  defp json(_), do: nil
end
