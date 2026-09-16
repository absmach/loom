defmodule Loom.Code.CLIAgentTest do
  use ExUnit.Case, async: true
  alias Loom.Code.CLIAgent

  test "extracts correlated provider final messages and rejects exit-zero failures" do
    stream =
      Enum.map_join(
        [
          %{"type" => "thread.started", "thread_id" => "x"},
          %{
            "type" => "item.completed",
            "item" => %{"type" => "agent_message", "text" => "{\"plan\":\"inspect\"}"}
          }
        ],
        "\n",
        &IO.iodata_to_binary(:json.encode(&1))
      )

    assert {:ok, %{"plan" => "inspect"}} = CLIAgent.decode(:plan, stream)

    assert {:error, :agent_reported_error} =
             CLIAgent.decode(:plan, stream <> "\n{\"type\":\"turn.failed\"}")

    assert {:error, :agent_reported_error} =
             CLIAgent.decode(:code, "{\"is_error\":true,\"result\":\"bad\"}")

    assert {:error, :invalid_agent_response} = CLIAgent.decode(:review, "{\"approved\":\"yes\"}")

    assert {:ok, %{"approved" => false, "feedback" => "fix"}} =
             CLIAgent.decode(
               :review,
               "{\"result\":\"{\\\"approved\\\":false,\\\"feedback\\\":\\\"fix\\\"}\"}"
             )
  end

  test "custom command receives one prompt argument and returns structured output" do
    request = %{
      worktree: System.tmp_dir!(),
      objective: "fixture",
      state: %{},
      timeout_ms: 2000,
      max_output_bytes: 4096
    }

    assert {:ok, %{"plan" => "fixture plan"}} =
             CLIAgent.execute(:plan, request, %{
               provider: :command,
               command: "python3",
               extra_args: [
                 "-c",
                 "import json,sys; assert len(sys.argv)==2; print(json.dumps({'plan':'fixture plan'}))"
               ]
             })
  end
end
