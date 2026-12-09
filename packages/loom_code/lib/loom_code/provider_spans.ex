# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.ProviderSpans do
  @moduledoc false

  # Correlate only documented provider identities. Raw IDs never leave this
  # invocation: a fresh HMAC namespace prevents transcript correlation in storage.
  # Provider payloads, names, arguments, output and errors are never copied.
  def new do
    %{
      salt: :crypto.strong_rand_bytes(32),
      records: %{},
      thread: nil,
      model: nil,
      lanes: %{},
      stopped: false,
      saturated: false
    }
  end

  def discontinue(state), do: %{state | stopped: true, model: nil}

  def consume(%{stopped: true} = state, _, _, _, _), do: state

  def consume(state, provider, document, at, emit) do
    event(state, provider, document, at, emit)
  rescue
    _ -> discontinue(state)
  catch
    :exit, :shutdown -> exit(:shutdown)
    :exit, {:shutdown, _} = reason -> exit(reason)
    _, _ -> discontinue(state)
  end

  defp event(state, :codex, %{"type" => "thread.started", "thread_id" => id}, _, _) do
    if id?(id), do: %{state | thread: id}, else: %{state | thread: nil}
  end

  defp event(
         state,
         :codex,
         %{"type" => type, "item" => %{"id" => id, "type" => kind} = item},
         at,
         emit
       )
       when type in ["item.started", "item.completed"] and
              kind in ["command_execution", "mcp_tool_call", "file_change", "web_search"] do
    if id?(state.thread) and id?(id) do
      key = key(state, [:codex, state.thread, id])

      name =
        %{
          "command_execution" => "Codex command",
          "mcp_tool_call" => "Codex MCP tool",
          "file_change" => "Codex file change",
          "web_search" => "Codex web search"
        }[kind]

      cond do
        type == "item.started" ->
          start(state, key, "tool", name, :null, at, emit)

        state.records[key] && state.records[key]["name"] != name ->
          discontinue(state)

        item["status"] == "failed" ->
          finish(state, key, "failed", at, emit)

        kind == "command_execution" and is_integer(item["exit_code"]) ->
          finish(
            state,
            key,
            if(item["exit_code"] == 0, do: "completed", else: "failed"),
            at,
            emit
          )

        item["status"] == "completed" ->
          finish(state, key, "completed", at, emit)

        true ->
          state
      end
    else
      state
    end
  end

  # A terminal OpenCode part includes both producer endpoints. The CLI does not
  # promise to emit its running state, so this is a complete snapshot, not a pair.
  defp event(
         state,
         :opencode,
         %{
           "type" => "tool_use",
           "sessionID" => session,
           "part" => %{
             "type" => "tool",
             "sessionID" => session,
             "messageID" => message,
             "callID" => call,
             "id" => part,
             "state" => %{"status" => status, "time" => %{"start" => first, "end" => last}}
           }
         },
         _,
         emit
       )
       when status in ["completed", "error"] do
    if Enum.all?([session, message, call, part], &id?/1) and time?(first) and time?(last) do
      report =
        snapshot(
          key(state, [:opencode, session, message, call, part]),
          "tool",
          "OpenCode tool",
          :null,
          "producer_unix_ms",
          first,
          last,
          if(status == "error", do: "failed", else: "completed")
        )

      retain(state, report, emit)
    else
      state
    end
  end

  # Complete Claude messages may contain several tool blocks. Process each exact
  # ID independently; no message-wide success or nearest-message pairing.
  defp event(
         state,
         :claude,
         %{"type" => type, "session_id" => session, "message" => %{"content" => blocks} = message} =
           doc,
         at,
         emit
       )
       when type in ["assistant", "user"] and is_list(blocks) do
    if id?(session) and length(blocks) <= 64 and parent?(doc["parent_tool_use_id"]) do
      Enum.reduce(blocks, state, fn block, acc ->
        claude_tool(
          acc,
          type,
          session,
          root_parent(doc["parent_tool_use_id"]),
          message["id"],
          block,
          at,
          emit
        )
      end)
    else
      state
    end
  end

  # Optional --include-partial-messages emits an ordered main-session message
  # stream. message_stop has no message ID; only an unambiguous open message in
  # that same session can consume it. Nested subagent streams are not assumed.
  defp event(
         state,
         :claude,
         %{
           "type" => "stream_event",
           "session_id" => session,
           "parent_tool_use_id" => parent,
           "event" => %{"type" => "message_start", "message" => %{"id" => id}}
         },
         at,
         emit
       )
       when parent in [nil, :null] do
    if id?(session) and id?(id) do
      key = key(state, [:claude, session, :model, id])
      lane = key(state, [:claude, session])

      case state.model do
        nil ->
          next = start(state, key, "model", "Claude model message", :null, at, emit)

          if match?(%{"status" => "running"}, next.records[key]),
            do: %{next | model: {lane, key}},
            else: next

        {^lane, ^key} ->
          state

        _ ->
          %{state | model: :ambiguous}
      end
    else
      %{state | model: :ambiguous}
    end
  end

  defp event(
         %{model: {lane, key}} = state,
         :claude,
         %{
           "type" => "stream_event",
           "session_id" => session,
           "parent_tool_use_id" => parent,
           "event" => %{"type" => "message_stop"}
         },
         at,
         emit
       )
       when parent in [nil, :null] do
    if id?(session) and lane == key(state, [:claude, session]),
      do: %{finish(state, key, "completed", at, emit) | model: nil},
      else: state
  end

  defp event(state, _, _, _, _), do: state

  defp claude_tool(
         state,
         "assistant",
         session,
         outer,
         message,
         %{"type" => "tool_use", "id" => id},
         at,
         emit
       ) do
    if id?(id) and id?(message) do
      model = key(state, [:claude, session, :model, message])

      parent =
        cond do
          is_nil(outer) and Map.has_key?(state.records, model) -> model
          is_binary(outer) -> key(state, [:claude, session, :tool, outer])
          true -> :null
        end

      tool = key(state, [:claude, session, :tool, id])
      lane = key(state, [:claude, session, :lane, outer])

      if Map.has_key?(state.lanes, tool) and state.lanes[tool] != lane do
        discontinue(state)
      else
        next = start(state, tool, "tool", "Claude tool", parent, at, emit)

        if Map.has_key?(next.records, tool),
          do: %{next | lanes: Map.put(next.lanes, tool, lane)},
          else: next
      end
    else
      state
    end
  end

  defp claude_tool(
         state,
         "user",
         session,
         outer,
         _,
         %{"type" => "tool_result", "tool_use_id" => id} = block,
         at,
         emit
       ) do
    if id?(id) and block["is_error"] in [nil, false, true] and
         state.lanes[key(state, [:claude, session, :tool, id])] ==
           key(state, [:claude, session, :lane, outer]),
       do:
         finish(
           state,
           key(state, [:claude, session, :tool, id]),
           if(block["is_error"] == true, do: "failed", else: "completed"),
           at,
           emit
         ),
       else: state
  end

  defp claude_tool(state, _, _, _, _, _, _, _), do: state

  defp start(state, key, kind, name, parent, at, emit) do
    report = snapshot(key, kind, name, parent, "adapter_observed_unix_ms", at, :null, "running")

    case state.records[key] do
      nil ->
        retain(state, report, emit)

      previous ->
        if Map.take(previous, ~w(kind name parent_span_id)) ==
             Map.take(report, ~w(kind name parent_span_id)), do: state, else: discontinue(state)
    end
  end

  defp finish(state, key, status, at, emit) do
    case state.records[key] do
      nil -> state
      %{"status" => ^status} -> state
      report -> retain(state, %{report | "status" => status, "finished_at_unix_ms" => at}, emit)
    end
  end

  defp retain(%{stopped: true} = state, _, _), do: state

  defp retain(state, report, emit) do
    id = report["span_id"]
    previous = state.records[id]

    cond do
      previous == report ->
        state

      previous && previous["status"] != "running" ->
        discontinue(state)

      is_nil(previous) and (state.saturated or map_size(state.records) >= 64) ->
        state

      report["parent_span_id"] != :null and
          not Map.has_key?(state.records, report["parent_span_id"]) ->
        state

      true ->
        case emit.(report) do
          {:ok, _} -> %{state | records: Map.put(state.records, id, report)}
          {:error, %{code: :span_limit_reached}} -> %{state | saturated: true}
          _ -> discontinue(state)
        end
    end
  end

  defp snapshot(id, kind, name, parent, clock, first, last, status),
    do: %{
      "schema_version" => 1,
      "span_id" => id,
      "parent_span_id" => parent,
      "kind" => kind,
      "name" => name,
      "clock" => clock,
      "started_at_unix_ms" => first,
      "finished_at_unix_ms" => last,
      "status" => status
    }

  defp key(state, parts),
    do:
      :crypto.mac(:hmac, :sha256, state.salt, :erlang.term_to_binary(parts))
      |> Base.encode16(case: :lower)

  defp id?(id) when is_binary(id) and byte_size(id) in 1..256,
    do: String.valid?(id) and String.trim(id) != ""

  defp id?(_), do: false
  defp root_parent(id) when id in [nil, :null], do: nil
  defp root_parent(id), do: id
  defp parent?(id), do: id in [nil, :null] or id?(id)
  defp time?(time), do: is_integer(time) and time >= 0 and time <= 9_007_199_254_740_991
end
