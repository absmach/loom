defmodule LoomRequestTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, %{actor: %{authority_ref: "grant"}}, _, _), do: :allow
    def authorize(_, _, _, _), do: :deny
  end

  # Waits for a question, answers it (unless silent), then waits for "done".
  defmodule Assistant do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      if envelope.input["workflow"]["mode"] == "early" do
        send(owner, {:respond_early, Loom.Journal.respond(options, "q1", %{"x" => 1})})
      end

      {:ok, %{"q" => question}} = Loom.Journal.wait(options, "q1", "question", 30_000)

      if envelope.input["workflow"]["mode"] != "silent" do
        :ok = Loom.Journal.respond(options, "q1", %{"answer" => String.upcase(question)})
      end

      _ = Loom.Journal.wait(options, "done", "done", 30_000)
      Loom.Operation.result(envelope, :completed, %{"asked" => question})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "requests"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"agent.assist", "1"} => %{
             module: Assistant,
             options: %{owner: self()},
             effect: :read_only,
             journaled: true
           }
         }}
      )

    %{i: i}
  end

  defp submit(i, id, mode) do
    definition =
      Loom.Workflow.new("assist",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 2,
          max_attempts: 1,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("assist", "agent.assist", "1")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, %{"mode" => mode}))

    run
  end

  defp ask(i, run, id, question, timeout \\ 5_000, name \\ "question") do
    Loom.send_request(i, @context, %{
      request_id: id,
      workflow_id: run,
      step_id: "assist",
      name: name,
      value: %{"q" => question},
      timeout_ms: timeout
    })
  end

  defp await_waiting(i, run, name, tries \\ 300) do
    {:ok, s} = Loom.get(i, @context, run)
    step = hd(s.steps)

    cond do
      step.status == :waiting_signal and step[:yield][:signal_name] == name -> :ok
      tries == 0 -> flunk("step never waited for #{name}")
      true -> Process.sleep(10) && await_waiting(i, run, name, tries - 1)
    end
  end

  test "a request is answered by the step and retries return the same response", %{i: i} do
    run = submit(i, "answer", "answer")
    await_waiting(i, run, "question")

    assert {:ok, %{response: %{"answer" => "HELLO"}}} = ask(i, run, "r1", "hello")
    assert {:ok, %{response: %{"answer" => "HELLO"}}} = ask(i, run, "r1", "hello")
    assert {:error, %{code: :idempotency_conflict}} = ask(i, run, "r1", "different")

    # The step moved on to its next wait; a new question is not accepted there.
    await_waiting(i, run, "done")
    assert {:error, %{code: :request_not_accepted}} = ask(i, run, "r2", "again")
    assert {:error, %{code: :request_not_accepted}} = ask(i, run, "r3", "x", 1_000, "done-ish")
  end

  test "a step that does not answer times out the caller, which can retry", %{i: i} do
    run = submit(i, "silent", "silent")
    await_waiting(i, run, "question")
    started = System.monotonic_time(:millisecond)
    assert {:error, %{code: :request_timeout}} = ask(i, run, "slow", "hi", 300)
    assert System.monotonic_time(:millisecond) - started >= 300
    # Delivered once: the step resumed and now waits for "done".
    await_waiting(i, run, "done")
    assert {:error, %{code: :request_timeout}} = ask(i, run, "slow", "hi", 100)
  end

  test "responding without a request and asking an unknown step are errors", %{i: i} do
    run = submit(i, "early", "early")
    assert_receive {:respond_early, {:error, %{code: :respond_without_request}}}, 2_000
    await_waiting(i, run, "question")
    {:ok, other} = Loom.get(i, @context, run)

    assert {:error, %{code: :not_found}} =
             Loom.send_request(i, @context, %{
               request_id: "x",
               workflow_id: other.workflow_id,
               step_id: "missing",
               name: "question",
               value: %{},
               timeout_ms: 100
             })
  end
end
