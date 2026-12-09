# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomJournalAskTest do
  # A journaled step asks a person and waits for the answer without a worker.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  @schema %{
    "type" => "object",
    "required" => ["approved"],
    "properties" => %{"approved" => %{"type" => "boolean"}}
  }

  # Asks before a refund, then asks again for a note; reports each attempt.
  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner, schema: schema} = options) do
      send(owner, {:attempt, envelope.workflow_id})
      timeout = envelope.input["workflow"]["timeout_ms"] || 600_000

      case Loom.Journal.ask(options, "refund", %{"action" => "refund", "amount" => 120},
             answer_schema: schema,
             timeout_ms: timeout
           ) do
        :timeout ->
          Loom.Operation.result(envelope, :completed, %{"answer" => "timeout"})

        {:ok, answer} ->
          {:ok, note} = Loom.Journal.ask(options, "note", "Anything to add?")
          Loom.Operation.result(envelope, :completed, %{"answer" => answer, "note" => note})
      end
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "ask"},
    actor: %{id: "reviewer", authority_ref: "grant"}
  }

  setup do
    spec = [
      id: Loom.PostgresTestStorage.id(),
      storage: Loom.PostgresTestStorage.storage(),
      authorization: %{module: Policy, options: %{}},
      operations: %{
        {"agent", "1"} => %{
          module: Agent,
          options: %{owner: self(), schema: @schema},
          effect: :read_only,
          journaled: true
        }
      }
    ]

    %{spec: spec, i: start(spec)}
  end

  defp start(spec), do: start_supervised!(Supervisor.child_spec({Loom, spec}, id: :ask))

  defp submit(i, id, input \\ %{}) do
    d =
      Loom.Workflow.new("ask",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 4,
          max_attempts: 4,
          max_duration_ms: 3_600_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("agent", "agent", "1")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, input))

    run
  end

  defp question(i, run, key) do
    Enum.find_value(1..400, fn _ ->
      {:ok, s} = Loom.get(i, @context, run)
      Enum.find(s.questions, &(&1.key == key)) || (Process.sleep(25) && nil)
    end) || flunk("no open question #{key}")
  end

  defp answer(i, run, answer, extra \\ %{}) do
    Loom.answer(
      i,
      @context,
      Map.merge(
        %{
          command_id: "a-#{System.unique_integer([:positive])}",
          workflow_id: run,
          step_id: "agent",
          answer: answer
        },
        extra
      )
    )
  end

  test "a question is listed, checked against its schema and answered", %{i: i} do
    run = submit(i, "refund")
    q = question(i, run, "refund")
    assert q.question == %{"action" => "refund", "amount" => 120}
    assert q.answer_schema == @schema and q.step_id == "agent"
    assert is_integer(q.asked_at_unix_ms) and q.deadline_unix_ms > q.asked_at_unix_ms

    assert {:error, %{code: :answer_schema_mismatch}} = answer(i, run, %{"approved" => "yes"})

    assert {:error, %{code: :question_not_waiting}} =
             answer(i, run, %{"approved" => true}, %{key: "other"})

    assert {:error, %{code: :unknown_step}} =
             answer(i, run, %{"approved" => true}, %{step_id: "nope"})

    {:ok, s} = Loom.get(i, @context, run)

    assert {:error, %{code: :reserved_signal}} =
             Loom.signal(i, @context, %{
               schema_version: 1,
               command_id: "fake",
               workflow_id: run,
               expected_revision: s.revision,
               step_id: "agent",
               signal_name: "loom:answer",
               value: %{"approved" => true}
             })

    assert {:ok, %{accepted: true}} = answer(i, run, %{"approved" => true}, %{key: "refund"})

    # The step resumes and asks its next question; only that one is open.
    note = question(i, run, "note")
    assert note.answer_schema == :null
    {:ok, s} = Loom.get(i, @context, run)
    assert Enum.map(s.questions, & &1.key) == ["note"]

    assert {:ok, _} = answer(i, run, "all good")
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"answer" => %{"approved" => true}, "note" => "all good"}
    assert done.questions == []
    assert {:error, %{code: :workflow_not_active}} = answer(i, run, "late")

    {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "agent")

    assert %{status: :completed, result: %{"approved" => true}} =
             Enum.find(entries, &(&1.key == "refund"))
  end

  test "a question nobody answers times out", %{i: i} do
    run = submit(i, "silence", %{"timeout_ms" => 1000})
    question(i, run, "refund")
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"answer" => "timeout"}
    assert {:error, %{code: :workflow_not_active}} = answer(i, run, %{"approved" => true})
  end

  @tag :postgres
  test "an open question survives a restart and is answered after it", c do
    run = submit(c.i, "restart")
    question(c.i, run, "refund")
    :ok = stop_supervised(:ask)
    i = start(c.spec)
    question(i, run, "refund")

    assert {:ok, _} =
             Enum.find_value(1..100, fn _ ->
               case answer(i, run, %{"approved" => false}) do
                 {:ok, _} = ok -> ok
                 _ -> Process.sleep(50) && nil
               end
             end)

    question(i, run, "note")
    {:ok, _} = answer(i, run, :null)
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output["answer"] == %{"approved" => false}
  end
end
