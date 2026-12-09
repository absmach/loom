# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.ProviderSpanIntegrationTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Redactor do
    def redact(%{metadata: %{"loom_span" => _}}, %{withhold: true}), do: :drop
    def redact(record, _), do: {:ok, record}
  end

  defmodule Operation do
    def execute(envelope, options) do
      result = Loom.Code.CLIAgent.execute(:plan, options.request, options)

      {status, output} =
        case result do
          {:ok, output} -> {:completed, output}
          _ -> {:failed, %{"reason" => "CLI failed"}}
        end

      Loom.Operation.result(envelope, status, output)
    end
  end

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "loom-span-cli-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir_p!(root)
    command = Path.join(root, "fixture")

    File.write!(command, """
    #!/usr/bin/env python3
    import os,sys,base64,time
    for line in base64.b64decode(os.environ['LOOM_FIXTURE_STREAM']).splitlines(keepends=True):
      mid=len(line)//2
      sys.stdout.buffer.write(line[:mid]);sys.stdout.flush()
      time.sleep(.002)
      sys.stdout.buffer.write(line[mid:]);sys.stdout.flush()
    sys.exit(int(os.environ.get('LOOM_FIXTURE_EXIT','0')))
    """)

    File.chmod!(command, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, command: command}
  end

  defp run(t, provider, documents, opts \\ []) do
    token = "provider-span-" <> Base.encode16(:crypto.strong_rand_bytes(8))
    output = Enum.map_join(documents, "\n", &IO.iodata_to_binary(:json.encode(&1))) <> "\n"

    options = %{
      provider: provider,
      command: t.command,
      request: %{
        worktree: t.root,
        objective: "offline fixture",
        state: %{},
        timeout_ms: 5000,
        max_output_bytes: 262_144
      },
      env: %{
        "LOOM_FIXTURE_STREAM" => Base.encode64(output),
        "LOOM_FIXTURE_EXIT" => to_string(Keyword.get(opts, :exit, 0))
      }
    }

    instance =
      start_supervised!(
        {Loom,
         id: token,
         storage: Loom.Code.TestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         activity: %{module: Redactor, options: %{withhold: Keyword.get(opts, :withhold, false)}},
         operations: %{
           {"fixture.draft", "1"} => %{module: Operation, options: options, effect: :read_only}
         }},
        id: token
      )

    context = %{
      schema_version: 1,
      scope: %{application: "provider-spans", tenant: token, resource: "fixture"},
      actor: %{id: "operator", authority_ref: "fixture"}
    }

    definition = Loom.Testing.fixture()
    definition = %{definition | steps: [hd(definition.steps)]}

    {:ok, %{workflow_id: workflow}} =
      Loom.submit(instance, context, Loom.Workflow.submission(definition, token, token, %{}))

    status = if Keyword.get(opts, :exit, 0) == 0, do: :completed, else: :failed

    {:ok, snapshot} =
      Loom.Testing.await_status(instance, context, workflow, status, timeout: 10000)

    attempt = hd(hd(snapshot.steps).attempts).attempt_id
    {:ok, page} = Loom.spans(instance, context, workflow, "draft", attempt)
    {:ok, activity} = Loom.activity(instance, context, workflow, "draft", attempt)
    {:ok, evidence} = Loom.attempt(instance, context, workflow, "draft", attempt)
    {page, activity, evidence}
  end

  defp codex_start(id),
    do: %{
      "type" => "item.started",
      "item" => %{
        "id" => id,
        "type" => "command_execution",
        "status" => "in_progress",
        "command" => "SECRET"
      }
    }

  defp codex_end(id, code),
    do: %{
      "type" => "item.completed",
      "item" => %{
        "id" => id,
        "type" => "command_execution",
        "status" => "completed",
        "exit_code" => code,
        "aggregated_output" => "SECRET"
      }
    }

  defp codex_final,
    do: [
      %{
        "type" => "item.completed",
        "item" => %{"type" => "agent_message", "text" => "{\"plan\":\"fixture\"}"}
      },
      %{"type" => "turn.completed", "usage" => %{"input_tokens" => 12, "output_tokens" => 3}}
    ]

  test "Codex CLI reaches retained native spans with observation clocks and independent usage",
       t do
    docs =
      [
        %{"type" => "thread.started", "thread_id" => "PRIVATE-thread"},
        %{"type" => "turn.started"},
        codex_start("a"),
        codex_start("b"),
        codex_end("a", 1),
        codex_end("b", 0)
      ] ++ codex_final()

    {page, activity, evidence} = run(t, :codex, docs)
    assert [a, b] = page.spans
    assert a.status == "failed" and b.status == "completed"
    assert a.clock == "adapter_observed_unix_ms"
    assert a.started_at_unix_ms <= b.started_at_unix_ms
    assert b.started_at_unix_ms <= a.finished_at_unix_ms
    assert evidence.measurements.status == :reported
    refute inspect({page, activity}) =~ "SECRET"
    refute inspect({page, activity}) =~ "PRIVATE"
  end

  test "Claude partial messages link model and tool identities without copying transcript fields",
       t do
    stream = fn event ->
      %{
        "type" => "stream_event",
        "session_id" => "PRIVATE-session",
        "parent_tool_use_id" => :null,
        "event" => event
      }
    end

    docs = [
      stream.(%{"type" => "message_start", "message" => %{"id" => "PRIVATE-message"}}),
      %{
        "type" => "assistant",
        "session_id" => "PRIVATE-session",
        "parent_tool_use_id" => :null,
        "message" => %{
          "id" => "PRIVATE-message",
          "content" => [
            %{"type" => "tool_use", "id" => "PRIVATE-tool", "name" => "SECRET", "input" => %{}}
          ]
        }
      },
      stream.(%{"type" => "message_stop"}),
      %{
        "type" => "user",
        "session_id" => "PRIVATE-session",
        "parent_tool_use_id" => :null,
        "message" => %{
          "content" => [
            %{
              "type" => "tool_result",
              "tool_use_id" => "PRIVATE-tool",
              "content" => "SECRET",
              "is_error" => true
            }
          ]
        }
      },
      %{"type" => "result", "subtype" => "success", "result" => "{\"plan\":\"fixture\"}"}
    ]

    {page, activity, _} = run(t, :claude, docs)
    assert [model, tool] = page.spans
    assert model.kind == "model" and tool.parent_span_id == model.span_id
    assert model.status == "completed" and tool.status == "failed"
    assert model.finished_at_unix_ms <= tool.finished_at_unix_ms
    refute inspect({page, activity}) =~ "PRIVATE"
    refute inspect({page, activity}) =~ "SECRET"
  end

  test "OpenCode terminal tool snapshots retain supplied boundaries", t do
    now = System.system_time(:millisecond)

    docs = [
      %{
        "type" => "tool_use",
        "sessionID" => "session",
        "part" => %{
          "id" => "part",
          "type" => "tool",
          "sessionID" => "session",
          "messageID" => "message",
          "callID" => "call",
          "state" => %{"status" => "completed", "time" => %{"start" => now - 120, "end" => now}}
        }
      },
      %{"type" => "text", "part" => %{"text" => "{\"plan\":\"fixture\"}"}},
      %{"type" => "step_finish", "part" => %{"reason" => "stop"}}
    ]

    {page, _, _} = run(t, :opencode, docs)

    assert [%{clock: "producer_unix_ms", duration_ms: 120, finished_at_unix_ms: ^now}] =
             page.spans
  end

  test "redaction does not fail a CLI and withheld lines or process failure do not synthesize finishes",
       t do
    prefix = [
      %{"type" => "thread.started", "thread_id" => "thread"},
      %{"type" => "turn.started"},
      codex_start("a")
    ]

    {page, _, evidence} =
      run(t, :codex, prefix ++ [codex_end("a", 0)] ++ codex_final(), withhold: true)

    assert page.spans == []
    assert evidence.measurements.status == :reported
    {page, _, _} = run(t, :codex, prefix, exit: 1)
    assert [%{status: "running", finished_at_unix_ms: :null}] = page.spans

    {page, _, evidence} =
      run(
        t,
        :codex,
        prefix ++
          [%{"type" => "unknown", "payload" => String.duplicate("x", 65536)}, codex_end("a", 0)] ++
          codex_final()
      )

    assert [%{status: "running", finished_at_unix_ms: :null}] = page.spans
    assert evidence.measurements.status == :unknown
  end
end
