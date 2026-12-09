# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomRequestTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, %{actor: %{authority_ref: "grant"}}, _, _), do: :allow
    def authorize(_, _, _, _), do: :deny
  end

  # Waits for a question and answers it (unless silent); "answer" and "schema" are
  # busy for a moment and then answer a second question; then waits for "done".
  defmodule Assistant do
    @behaviour Loom.Operation
    @question %{
      "type" => "object",
      "required" => ["q"],
      "properties" => %{"q" => %{"type" => "string"}}
    }

    def execute(envelope, %{owner: owner} = options) do
      mode = envelope.input["workflow"]["mode"]

      if mode == "early" do
        send(owner, {:respond_early, Loom.Journal.respond(options, "q1", %{"x" => 1})})
      end

      schema = if mode == "schema", do: [schema: @question], else: []
      {:ok, %{"q" => question}} = Loom.Journal.wait(options, "q1", "question", 30_000, schema)

      if mode != "silent" do
        :ok = Loom.Journal.respond(options, "q1", %{"answer" => String.upcase(question)})
      end

      if mode in ["answer", "schema"] do
        # Busy between the two waits: a request sent now is queued.
        Process.sleep(200)
        {:ok, %{"q" => next}} = Loom.Journal.wait(options, "q2", "question", 30_000, schema)
        :ok = Loom.Journal.respond(options, "q2", %{"answer" => String.upcase(next)})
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

    # The step is busy now: the next question waits for its next wait.
    assert {:ok, %{response: %{"answer" => "AGAIN"}}} = ask(i, run, "r2", "again")

    # It waits for "done" now and asks no more questions: these stay queued.
    await_waiting(i, run, "done")
    assert {:error, %{code: :request_timeout}} = ask(i, run, "r3", "late", 300)
    assert {:error, %{code: :request_timeout}} = ask(i, run, "r4", "x", 300, "done-ish")

    # "done" ends the run without a response; what was never delivered is refused.
    assert {:error, %{code: :workflow_finished_without_response}} =
             ask(i, run, "fin", "bye", 5_000, "done")

    assert {:error, %{code: :request_not_accepted}} = ask(i, run, "r3", "late", 300)
    assert {:error, %{code: :request_not_accepted}} = ask(i, run, "r5", "new", 300)
  end

  test "requests sent before the step waits are queued and delivered in order", %{i: i} do
    run = submit(i, "queued", "answer")
    first = Task.async(fn -> ask(i, run, "a", "first") end)
    Process.sleep(50)
    second = Task.async(fn -> ask(i, run, "b", "second") end)
    assert {:ok, %{response: %{"answer" => "FIRST"}}} = Task.await(first, 6_000)
    assert {:ok, %{response: %{"answer" => "SECOND"}}} = Task.await(second, 6_000)

    {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "assist")
    results = for %{key: k, result: r} <- entries, k in ["q1", "q2"], into: %{}, do: {k, r}
    assert results == %{"q1" => %{"q" => "first"}, "q2" => %{"q" => "second"}}
  end

  # What a restart leaves of a request recorded for the step's wait but never
  # delivered to it.
  defp cut_short(i, run, id, question, wait) do
    {:ok, digest} =
      :loom_protocol.digest(:workflow_request, %{
        schema_version: 1,
        request_id: id,
        workflow_id: run,
        step_id: "assist",
        name: "question",
        value: %{"q" => question},
        timeout_ms: 1
      })

    store = :loom_services.store(:loom_instance.options(i))
    [task] = :loom_store.workflow_records(store, :tasks, run)
    key = {:workflow_request, @context.scope, id}
    data = %{version: 1, digest: digest, workflow_id: run, task_id: elem(task, 1), key: wait}
    :ok = :loom_store.put(store, :capacity_controls, {:capacity_control, key, data})
  end

  test "a request whose delivery was cut short is delivered when retried", %{i: i} do
    run = submit(i, "cut", "answer")
    await_waiting(i, run, "question")
    cut_short(i, run, "cut-1", "hello", "q1")
    assert {:ok, %{response: %{"answer" => "HELLO"}}} = ask(i, run, "cut-1", "hello")
  end

  test "a retried request never gets the response to another one", %{i: i} do
    run = submit(i, "other", "answer")
    await_waiting(i, run, "question")
    cut_short(i, run, "mine", "mine", "q1")
    assert {:ok, %{response: %{"answer" => "THEIRS"}}} = ask(i, run, "theirs", "theirs")
    assert {:ok, %{response: %{"answer" => "MINE"}}} = ask(i, run, "mine", "mine")
    assert {:ok, %{response: %{"answer" => "THEIRS"}}} = ask(i, run, "theirs", "theirs")
  end

  test "a request sent twice at once is delivered once", %{i: i} do
    run = submit(i, "twice", "answer")
    await_waiting(i, run, "question")
    same = for _ <- 1..4, do: Task.async(fn -> ask(i, run, "same", "one") end)
    for t <- same, do: assert({:ok, %{response: %{"answer" => "ONE"}}} = Task.await(t, 6_000))
    assert {:ok, %{response: %{"answer" => "TWO"}}} = ask(i, run, "next", "two")
  end

  test "a queued request the wait's schema refuses is answered with the mismatch", %{i: i} do
    run = submit(i, "schema", "schema")
    bad = Task.async(fn -> ask(i, run, "bad", 7) end)
    Process.sleep(50)
    good = Task.async(fn -> ask(i, run, "good", "fine") end)
    assert {:error, %{code: :signal_schema_mismatch}} = Task.await(bad, 6_000)
    assert {:ok, %{response: %{"answer" => "FINE"}}} = Task.await(good, 6_000)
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
