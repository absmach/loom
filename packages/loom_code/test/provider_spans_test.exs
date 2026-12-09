# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.ProviderSpansTest do
  use ExUnit.Case, async: true
  alias Loom.Code.ProviderSpans, as: Spans

  defp consume(state, provider, doc, at \\ 1000) do
    Spans.consume(state, provider, doc, at, fn report ->
      assert :loom_spans.valid(report)
      send(self(), {:span, report})
      {:ok, %{span_recorded: true}}
    end)
  end

  defp codex(type, id, kind \\ "command_execution", extra \\ %{}),
    do: %{"type" => type, "item" => Map.merge(%{"id" => id, "type" => kind}, extra)}

  defp thread(state \\ Spans.new()),
    do: consume(state, :codex, %{"type" => "thread.started", "thread_id" => "PRIVATE-session"})

  defp claude(type, blocks, parent \\ nil, session \\ "PRIVATE-session"),
    do: %{
      "type" => type,
      "session_id" => session,
      "parent_tool_use_id" => parent,
      "message" => %{"id" => "PRIVATE-message", "content" => blocks}
    }

  defp use_tool(id),
    do: %{
      "type" => "tool_use",
      "id" => id,
      "name" => "SECRET",
      "input" => %{"secret" => "SECRET"}
    }

  defp result(id, error \\ false),
    do: %{
      "type" => "tool_result",
      "tool_use_id" => id,
      "is_error" => error,
      "content" => "SECRET"
    }

  defp model(type, extra \\ %{}, session \\ "PRIVATE-session"),
    do: %{
      "type" => "stream_event",
      "session_id" => session,
      "parent_tool_use_id" => nil,
      "event" => Map.merge(%{"type" => type}, extra)
    }

  defp opencode(start \\ 1000, finish \\ 1500, status \\ "completed"),
    do: %{
      "type" => "tool_use",
      "sessionID" => "PRIVATE-session",
      "part" => %{
        "type" => "tool",
        "id" => "PRIVATE-part",
        "messageID" => "PRIVATE-message",
        "sessionID" => "PRIVATE-session",
        "callID" => "PRIVATE-call",
        "tool" => "SECRET",
        "state" => %{
          "status" => status,
          "input" => %{"secret" => "SECRET"},
          "output" => "SECRET",
          "time" => %{"start" => start, "end" => finish}
        }
      }
    }

  test "Codex exact items overlap and duplicates preserve original observed boundaries" do
    a = codex("item.started", "PRIVATE-a")
    b = codex("item.started", "PRIVATE-b", "mcp_tool_call")
    state = thread() |> consume(:codex, a, 1000) |> consume(:codex, b, 1100)
    assert_receive {:span, first}
    assert_receive {:span, second}
    assert first["span_id"] != second["span_id"]
    assert first["parent_span_id"] == :null
    assert first["clock"] == "adapter_observed_unix_ms"
    state = consume(state, :codex, a, 1200)
    refute_receive {:span, _}
    done = codex("item.completed", "PRIVATE-a", "command_execution", %{"exit_code" => 1})
    state = consume(state, :codex, done, 1300)
    assert_receive {:span, terminal}
    assert terminal["status"] == "failed"
    assert terminal["started_at_unix_ms"] == 1000
    assert terminal["finished_at_unix_ms"] == 1300
    state = consume(state, :codex, done, 1600)
    refute_receive {:span, _}

    state =
      consume(
        state,
        :codex,
        codex("item.completed", "PRIVATE-b", "mcp_tool_call", %{"status" => "completed"}),
        1700
      )

    assert_receive {:span, last}
    refute inspect(state.records) =~ "PRIVATE"
    assert last["finished_at_unix_ms"] == 1700
    other = consume(thread(), :codex, a)
    refute Map.keys(other.records) == [first["span_id"]]
  end

  test "missing starts and changed item kinds never acquire a fabricated interval" do
    state = consume(Spans.new(), :codex, codex("item.started", "a"))
    assert state.records == %{}

    state =
      consume(
        thread(),
        :codex,
        codex("item.completed", "a", "command_execution", %{"exit_code" => 0})
      )

    assert state.records == %{}
    state = consume(state, :codex, codex("item.started", "a"))
    assert_receive {:span, _}

    state =
      consume(
        state,
        :codex,
        codex("item.completed", "a", "mcp_tool_call", %{"status" => "completed"})
      )

    assert state.stopped
    refute_receive {:span, _}
  end

  test "Claude each tool ID has its own result and explicit parent or message link" do
    state =
      consume(
        Spans.new(),
        :claude,
        model("message_start", %{"message" => %{"id" => "PRIVATE-message"}})
      )

    assert_receive {:span, parent}
    state = consume(state, :claude, claude("assistant", [use_tool("a"), use_tool("b")]), 1100)
    assert_receive {:span, a}
    assert_receive {:span, b}
    assert a["parent_span_id"] == parent["span_id"]
    assert b["parent_span_id"] == parent["span_id"]
    state = consume(state, :claude, model("message_stop"), 1200)
    assert_receive {:span, closed_model}
    assert closed_model["finished_at_unix_ms"] == 1200
    state = consume(state, :claude, claude("assistant", [use_tool("nested")], "a"), 1300)
    assert_receive {:span, nested}
    assert nested["parent_span_id"] == a["span_id"]
    state = consume(state, :claude, claude("user", [result("nested")]), 1400)
    refute_receive {:span, _}
    state = consume(state, :claude, claude("user", [result("nested")], "a"), 1400)
    assert_receive {:span, closed_nested}
    assert closed_nested["span_id"] == nested["span_id"]
    state = consume(state, :claude, claude("user", [result("b", true), result("a")]), 1500)
    assert_receive {:span, closed_b}
    assert_receive {:span, closed_a}
    assert closed_b["status"] == "failed" and closed_a["status"] == "completed"
    refute inspect(state.records) =~ "SECRET"
    refute inspect(state.records) =~ "PRIVATE"
  end

  test "Claude missing parents, wrong sessions and ambiguous message streams remain unpaired" do
    state = consume(Spans.new(), :claude, claude("assistant", [use_tool("nested")], "missing"))
    assert state.records == %{}
    start = model("message_start", %{"message" => %{"id" => "one"}})
    state = consume(state, :claude, start)
    assert_receive {:span, _}
    state = consume(state, :claude, model("message_stop", %{}, "other"))
    refute_receive {:span, _}
    state = consume(state, :claude, model("message_start", %{"message" => %{"id" => "two"}}))
    state = consume(state, :claude, model("message_stop"))
    refute_receive {:span, _}
    assert state.model == :ambiguous
    assert Enum.all?(Map.values(state.records), &(&1["finished_at_unix_ms"] == :null))
  end

  test "OpenCode uses complete timestamps, suppresses identical repeats and preserves reversed clocks" do
    doc = opencode()
    state = consume(Spans.new(), :opencode, doc, 9999)
    assert_receive {:span, report}
    assert report["started_at_unix_ms"] == 1000 and report["finished_at_unix_ms"] == 1500
    assert report["clock"] == "producer_unix_ms"
    state = consume(state, :opencode, doc)
    refute_receive {:span, _}
    assert consume(state, :opencode, opencode(1000, 1600)).stopped
    consume(Spans.new(), :opencode, opencode(1500, 1000, "error"))
    assert_receive {:span, reversed}
    assert reversed["status"] == "failed"

    for bad <- [
          put_in(doc, ["part", "state", "time", "start"], "1000"),
          put_in(doc, ["part", "sessionID"], "other"),
          put_in(doc, ["part", "callID"], ""),
          put_in(doc, ["part", "state", "time"], %{})
        ] do
      assert consume(Spans.new(), :opencode, bad).records == %{}
    end

    refute_receive {:span, _}
  end

  test "unknown providers, malformed payloads and private labels are not interpreted" do
    for provider <- [:command, :mistral, :antigravity, :unknown],
        do: assert(consume(Spans.new(), provider, opencode()).records == %{})

    for provider <- [:codex, :claude, :opencode],
        doc <- [nil, 3, [], %{}, %{"type" => "future"}],
        do: assert(consume(Spans.new(), provider, doc).records == %{})

    refute_receive {:span, _}
  end

  test "bounded capture still closes retained calls and never closes on a lost stream" do
    state =
      Enum.reduce(1..64, thread(), fn n, state ->
        consume(state, :codex, codex("item.started", to_string(n)))
      end)

    assert map_size(state.records) == 64
    state = consume(state, :codex, codex("item.started", "extra"))
    assert map_size(state.records) == 64

    state =
      consume(
        state,
        :codex,
        codex("item.completed", "1", "command_execution", %{"exit_code" => 0}),
        2000
      )

    assert Enum.count(Map.values(state.records), &(&1["status"] == "completed")) == 1

    state =
      state
      |> Spans.discontinue()
      |> consume(
        :codex,
        codex("item.completed", "2", "command_execution", %{"exit_code" => 0}),
        2100
      )

    assert Enum.count(Map.values(state.records), &(&1["status"] == "completed")) == 1
  end

  test "capture errors stop reporting without escaping private failures" do
    doc = opencode()

    for emit <- [fn _ -> {:error, %{code: :forbidden}} end, fn _ -> raise "SECRET" end] do
      assert Spans.consume(Spans.new(), :opencode, doc, 1000, emit).stopped
    end

    assert catch_exit(
             Spans.consume(Spans.new(), :opencode, doc, 1000, fn _ -> exit(:shutdown) end)
           ) == :shutdown
  end
end
