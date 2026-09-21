defmodule Loom.Code.ProviderStreamTest do
  use ExUnit.Case, async: true
  alias Loom.Code.{CLIAgent, ProviderStream}

  setup do
    root = Path.join(System.tmp_dir!(), "loom-provider-#{System.system_time(:nanosecond)}")
    File.mkdir_p!(root)
    command = Path.join(root, "fixture")

    File.write!(command, """
    #!/usr/bin/env python3
    import os,sys,base64,time
    payload=base64.b64decode(os.environ['LOOM_FIXTURE_STREAM'])
    for line in payload.splitlines(keepends=True):
      midpoint=len(line)//2
      sys.stdout.buffer.write(line[:midpoint]); sys.stdout.flush()
      time.sleep(.01)
      sys.stdout.buffer.write(line[midpoint:]); sys.stdout.flush()
    time.sleep(.25)
    sys.exit(int(os.environ.get('LOOM_FIXTURE_EXIT', '0')))
    """)

    File.chmod!(command, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)

    %{
      command: command,
      request: %{
        worktree: root,
        objective: "fixture",
        state: %{},
        timeout_ms: 3000,
        max_output_bytes: 65536
      }
    }
  end

  defp stream(docs), do: Enum.map_join(docs, "\n", &IO.iodata_to_binary(:json.encode(&1))) <> "\n"

  defp docs(:codex),
    do: [
      %{"type" => "thread.started", "thread_id" => "PRIVATE"},
      %{"type" => "item.completed", "item" => %{"type" => "reasoning", "text" => "PRIVATE"}},
      %{
        "type" => "item.completed",
        "item" => %{
          "type" => "command_execution",
          "command" => "SECRET",
          "aggregated_output" => String.duplicate("SECRET", 700)
        }
      },
      %{
        "type" => "item.completed",
        "item" => %{"type" => "agent_message", "text" => "{\"plan\":\"inspect\"}"}
      },
      %{"type" => "turn.completed"}
    ]

  defp docs(:claude),
    do: [
      %{"type" => "system", "subtype" => "init", "tools" => String.duplicate("PRIVATE", 700)},
      %{
        "type" => "assistant",
        "message" => %{"content" => [%{"type" => "thinking", "thinking" => "PRIVATE"}]}
      },
      %{
        "type" => "assistant",
        "message" => %{
          "content" => [
            %{"type" => "tool_use", "name" => "SECRET", "input" => %{"command" => "SECRET"}}
          ]
        }
      },
      %{
        "type" => "user",
        "message" => %{"content" => [%{"type" => "tool_result", "content" => "SECRET"}]}
      },
      %{
        "type" => "result",
        "subtype" => "success",
        "is_error" => false,
        "result" => "{\"plan\":\"inspect\"}"
      }
    ]

  defp docs(:opencode),
    do: [
      %{"type" => "step_start", "sessionID" => "PRIVATE"},
      %{"type" => "reasoning", "part" => %{"text" => "PRIVATE"}},
      %{
        "type" => "tool_use",
        "part" => %{
          "tool" => "SECRET",
          "state" => %{"status" => "completed", "output" => String.duplicate("SECRET", 700)}
        }
      },
      %{"type" => "text", "part" => %{"text" => "{\"plan\":\"inspect\"}"}},
      %{"type" => "step_finish", "part" => %{"reason" => "stop"}}
    ]

  defp docs(:mistral),
    do: [
      %{"type" => "reasoning", "text" => "PRIVATE", "generationStatus" => "completed"},
      %{
        "type" => "effect",
        "title" => "SECRET",
        "detail" => String.duplicate("SECRET", 700),
        "state" => %{"status" => "completed"}
      },
      %{
        "type" => "message",
        "role" => "assistant",
        "generationStatus" => "completed",
        "content" => [%{"type" => "text", "text" => "{\"plan\":\"inspect\"}"}]
      }
    ]

  defp docs(:antigravity),
    do: [
      %{"event" => "init", "conversation_id" => "PRIVATE"},
      %{
        "event" => "step_update",
        "step_update" => %{
          "state" => "DONE",
          "step_type" => "thinking",
          "text_delta" => "PRIVATE"
        }
      },
      %{
        "event" => "step_update",
        "step_update" => %{
          "state" => "DONE",
          "step_type" => "agent_response",
          "text_delta" => String.duplicate("SECRET", 700)
        }
      },
      %{
        "event" => "result",
        "result" => %{"status" => "SUCCESS", "response" => "{\"plan\":\"inspect\"}"}
      }
    ]

  for provider <- [:codex, :claude, :opencode, :mistral, :antigravity] do
    @provider provider
    test "#{provider} CLI profile streams public labels and decodes its final result", fixture do
      provider = @provider
      owner = self()
      documents = docs(provider)

      expected =
        Enum.flat_map(documents, fn doc ->
          case ProviderStream.event(provider, doc) do
            {label, _} -> [label]
            nil -> []
          end
        end)

      # Concrete counts ensure the parser cannot pass by ignoring every provider event.
      assert length(expected) ==
               %{codex: 4, claude: 4, opencode: 4, mistral: 2, antigravity: 3}[provider]

      options = %{
        provider: provider,
        command: fixture.command,
        model: "fixture-model",
        env: %{"LOOM_FIXTURE_STREAM" => Base.encode64(stream(documents))},
        loom_activity: fn record ->
          send(owner, {:record, record})
          :ok
        end
      }

      task = Task.async(fn -> CLIAgent.execute(:plan, fixture.request, options) end)
      assert_receive {:record, %{text: "agent.started"}}, 1000

      for label <- expected do
        assert_receive {:record, record}, 1000
        assert record.text == label
        assert record.metadata["provider"] == to_string(provider)
        assert record.metadata["model"] == "fixture-model"
        refute inspect(record) =~ "SECRET"
        refute inspect(record) =~ "PRIVATE"
        assert byte_size(IO.iodata_to_binary(:json.encode(record))) < 4096
      end

      assert Task.yield(task, 0) == nil
      assert {:ok, %{"plan" => "inspect"}} = Task.await(task)
      assert_receive {:record, %{text: "agent.completed"}}
      refute_receive {:record, _}
    end
  end

  test "provider-specific terminal failures and missing completion cannot become success" do
    failures = [
      codex: %{"type" => "turn.failed", "error" => %{"message" => "PRIVATE"}},
      claude: %{"type" => "result", "subtype" => "error_max_turns", "is_error" => true},
      opencode: %{"type" => "error", "error" => %{"message" => "PRIVATE"}},
      mistral: %{
        "type" => "callback",
        "state" => %{"output" => %{"type" => "approval", "decision" => %{"type" => "deny"}}}
      },
      antigravity: %{
        "event" => "result",
        "result" => %{"status" => "ERROR", "error" => "PRIVATE"}
      }
    ]

    for {provider, failure} <- failures do
      assert {:error, :agent_reported_error} =
               CLIAgent.decode(:plan, stream(docs(provider) ++ [failure]), provider)
    end

    for provider <- [:codex, :opencode] do
      assert {:error, :incomplete_agent_response} =
               CLIAgent.decode(:plan, stream(Enum.drop(docs(provider), -1)), provider)
    end

    assert {:error, :agent_reported_error} =
             CLIAgent.decode(
               :plan,
               stream(
                 docs(:claude) ++
                   [
                     %{
                       "type" => "result",
                       "subtype" => "success",
                       "permission_denials" => [%{"tool" => "x"}]
                     }
                   ]
               ),
               :claude
             )

    invalid_final = %{
      "type" => "item.completed",
      "item" => %{"type" => "agent_message", "text" => "not the requested JSON"}
    }

    assert {:error, :invalid_agent_response} =
             CLIAgent.decode(
               :plan,
               stream(
                 Enum.drop(docs(:codex), -1) ++ [invalid_final, %{"type" => "turn.completed"}]
               ),
               :codex
             )
  end

  test "durable usage is reported before CLI exit despite unavailable activity", fixture do
    owner = self()

    documents =
      docs(:codex)
      |> List.replace_at(-1, %{
        "type" => "turn.completed",
        "usage" => %{"input_tokens" => 123, "output_tokens" => 0}
      })

    options = %{
      provider: :codex,
      command: fixture.command,
      env: %{
        "LOOM_FIXTURE_STREAM" => Base.encode64(stream(documents)),
        "LOOM_FIXTURE_EXIT" => "2"
      },
      loom_activity: fn _ -> {:error, :capture_limit_reached} end,
      loom_measurements: fn report ->
        send(owner, {:measurements, report})
        {:ok, %{}}
      end
    }

    task = Task.async(fn -> CLIAgent.execute(:plan, fixture.request, options) end)
    assert_receive {:measurements, %{status: :reported, counters: counters}}, 2000
    assert Enum.any?(counters, &(&1.name == "input_tokens" and &1.value == 123))
    assert Enum.any?(counters, &(&1.name == "output_tokens" and &1.value == 0))
    assert Task.yield(task, 0) == nil
    assert {:error, %{exit_status: 2}} = Task.await(task)
  end

  test "multiple terminal reports make absolute usage unknown rather than adding them", fixture do
    owner = self()
    report = %{"type" => "turn.completed", "usage" => %{"input_tokens" => 123}}

    options = %{
      provider: :codex,
      command: fixture.command,
      env: %{"LOOM_FIXTURE_STREAM" => Base.encode64(stream([report, report]))},
      loom_measurements: fn report ->
        send(owner, {:measurements, report})
        {:ok, %{}}
      end
    }

    assert {:error, :invalid_agent_response} = CLIAgent.execute(:plan, fixture.request, options)
    assert_receive {:measurements, %{status: :reported, counters: [%{value: 123}]}}
    assert_receive {:measurements, %{status: :unknown, counters: []}}
  end

  test "Codex terminal reports allow only bounded numeric tokens, including on a failed CLI exit",
       fixture do
    owner = self()

    report = %{
      "type" => "turn.completed",
      "usage" => %{
        "input_tokens" => 123,
        "cached_input_tokens" => 0,
        "output_tokens" => 11,
        "reasoning_output_tokens" => 2,
        "secret" => "PRIVATE"
      }
    }

    options = %{
      provider: :codex,
      command: fixture.command,
      env: %{"LOOM_FIXTURE_STREAM" => Base.encode64(stream([report])), "LOOM_FIXTURE_EXIT" => "2"},
      loom_activity: fn record ->
        send(owner, {:record, record})
        :ok
      end
    }

    assert {:error, %{exit_status: 2}} = CLIAgent.execute(:review, fixture.request, options)
    assert_receive {:record, %{text: "agent.started"}}
    assert_receive {:record, %{text: "turn.completed", metadata: metadata}}
    assert metadata["stage"] == "review"

    assert metadata["execution"]["usage"] == %{
             "scope" => "turn",
             "input_tokens" => 123,
             "cached_input_tokens" => 0,
             "output_tokens" => 11,
             "reasoning_output_tokens" => 2
           }

    refute inspect(metadata) =~ "PRIVATE"
    assert_receive {:record, %{text: "agent.failed"}}

    for bad <- [-1, 1.5, "123", nil, 9_007_199_254_740_992] do
      doc = %{"type" => "turn.completed", "usage" => %{"input_tokens" => bad}}
      refute Map.has_key?(ProviderStream.details("turn.completed", :codex, doc), "usage")
    end

    for provider <- [:command, :claude, :opencode, :mistral, :antigravity] do
      refute Map.has_key?(ProviderStream.details("turn.completed", provider, report), "usage")
    end
  end

  test "Codex tool errors are classified without retaining commands or error text" do
    for item <- [
          %{"type" => "command_execution", "exit_code" => 2, "command" => "SECRET"},
          %{"type" => "mcp_tool_call", "status" => "failed", "error" => "SECRET"}
        ] do
      assert {label, :warning} =
               ProviderStream.event(:codex, %{"type" => "item.completed", "item" => item})

      assert ProviderStream.details(label, :codex) == %{
               "schema_version" => 1,
               "category" => "tool",
               "status" => "failed"
             }

      refute label =~ "SECRET"
    end
  end

  test "provider parser does not accept JSON echoed in prompts, reasoning or tool results" do
    fake = %{"plan" => "untrusted"}

    for provider <- [:codex, :claude, :opencode, :mistral, :antigravity] do
      assert {:error, :invalid_agent_response} = CLIAgent.decode(:plan, stream([fake]), provider)

      assert ProviderStream.event(provider, %{"type" => "future.event", "text" => "PRIVATE"}) ==
               nil

      assert ProviderStream.event(provider, nil) == nil
    end

    assert {:error, :invalid_agent_response} =
             CLIAgent.decode(
               :plan,
               stream([
                 %{
                   "type" => "item.completed",
                   "item" => %{"type" => "reasoning", "text" => "{\"plan\":\"untrusted\"}"}
                 },
                 %{"type" => "turn.completed"}
               ]),
               :codex
             )
  end

  test "tool failures are visible without copying provider details" do
    assert {"tool.failed", :warning} =
             ProviderStream.event(
               :opencode,
               %{
                 "type" => "tool_use",
                 "part" => %{"state" => %{"status" => "error", "error" => "SECRET"}}
               }
             )

    assert {"tool.failed", :warning} =
             ProviderStream.event(
               :claude,
               %{
                 "type" => "user",
                 "message" => %{
                   "content" => [
                     %{"type" => "tool_result", "is_error" => true, "content" => "SECRET"}
                   ]
                 }
               }
             )

    assert {"step.completed:tool", :info} =
             ProviderStream.event(
               :antigravity,
               %{
                 "event" => "step_update",
                 "step_update" => %{
                   "state" => "DONE",
                   "step_type" => "tool",
                   "tool_info" => %{"output" => "SECRET"}
                 }
               }
             )
  end

  test "nonzero CLI exit discards raw output but records a content-free failure", fixture do
    owner = self()

    options = %{
      provider: :codex,
      command: fixture.command,
      env: %{
        "LOOM_FIXTURE_STREAM" => Base.encode64("PRIVATE SECRET\n"),
        "LOOM_FIXTURE_EXIT" => "2"
      },
      loom_activity: fn record ->
        send(owner, {:record, record})
        :ok
      end
    }

    assert {:error, %{reason: :nonzero_exit, exit_status: 2}} =
             result = CLIAgent.execute(:plan, fixture.request, options)

    refute inspect(result) =~ "PRIVATE"
    refute inspect(result) =~ "output"
    assert_receive {:record, %{text: "agent.started"}}
    assert_receive {:record, %{text: "agent.failed", level: :error}}
    refute_receive {:record, _}
  end

  test "CLI arguments enable each provider's streaming transport", fixture do
    for {provider, flag, format} <-
          [
            codex: {"--json", nil},
            claude: {"--output-format", "stream-json"},
            opencode: {"--format", "json"},
            mistral: {"--output", "streaming"},
            antigravity: {"--output-format", "stream-json"}
          ]
          |> Enum.map(fn {provider, {flag, format}} -> {provider, flag, format} end) do
      {_, args, _} = CLIAgent.invocation(:plan, fixture.request, %{provider: provider})
      assert flag in args
      if format, do: assert(Enum.at(args, Enum.find_index(args, &(&1 == flag)) + 1) == format)
      if provider == :claude, do: assert("--verbose" in args)
    end
  end

  test "capture errors do not turn successful CLI execution into an uncertain effect", fixture do
    options = %{
      provider: :codex,
      command: fixture.command,
      env: %{"LOOM_FIXTURE_STREAM" => Base.encode64(stream(docs(:codex)))},
      loom_activity: fn _ -> raise "PRIVATE capture failure" end
    }

    assert {:ok, %{"plan" => "inspect"}} = CLIAgent.execute(:plan, fixture.request, options)
  end

  test "output and time limits discard private captured output", fixture do
    options = %{
      provider: :codex,
      command: fixture.command,
      env: %{"LOOM_FIXTURE_STREAM" => Base.encode64(String.duplicate("PRIVATE", 1000) <> "\n")}
    }

    assert {:error, %{reason: "output_limit"}} =
             result =
             CLIAgent.execute(:plan, %{fixture.request | max_output_bytes: 1024}, options)

    refute inspect(result) =~ "PRIVATE"

    assert {:error, %{reason: "timeout"}} =
             result =
             CLIAgent.execute(:plan, %{fixture.request | timeout_ms: 50}, options)

    refute inspect(result) =~ "PRIVATE"
  end
end
