# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomStreamTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, %{actor: %{authority_ref: "grant"}}, _, _), do: :allow
    def authorize(_, _, _, _), do: :deny
  end

  # Emits tokens; in "gated" mode it waits for the test before each emit.
  defmodule Talker do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      send(
        owner,
        {:emitter, self(), fn channel, data -> Loom.Stream.emit(options, channel, data) end}
      )

      gated = envelope.input["workflow"]["mode"] == "gated"

      for token <- ["Hel", "lo", "!"] do
        if gated, do: receive(do: (:next -> :ok))
        {:ok, %{sequence: _}} = Loom.Stream.emit(options, "tokens", %{"text" => token})
      end

      big = String.duplicate("x", 17_000)
      send(owner, {:too_large, Loom.Stream.emit(options, "tokens", %{"text" => big})})
      Loom.Operation.result(envelope, :completed, %{"text" => "Hello!"})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "stream"},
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
           {"agent.talk", "1"} => %{module: Talker, options: %{owner: self()}, effect: :read_only}
         }}
      )

    %{i: i}
  end

  defp submit(i, id, mode) do
    definition =
      Loom.Workflow.new("talk",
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
      |> Loom.Workflow.operation("talk", "agent.talk", "1")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, %{"mode" => mode}))

    run
  end

  defp texts(page), do: Enum.map(page.entries, & &1.data["text"])

  test "entries are ordered, resumable and complete once the run finishes", %{i: i} do
    run = submit(i, "plain", "plain")
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed)
    assert_received {:too_large, {:error, %{code: :stream_entry_too_large}}}

    {:ok, first} = Loom.stream(i, @context, run, limit: 2)
    assert texts(first) == ["Hel", "lo"]
    assert Enum.map(first.entries, & &1.sequence) == [1, 2]
    assert hd(first.entries).step_id == "talk" and hd(first.entries).channel == "tokens"
    refute first.complete

    {:ok, rest} = Loom.stream(i, @context, run, after: first.next_after)
    assert texts(rest) == ["!"]
    assert rest.complete and rest.workflow_status == :completed and rest.next_after == 3

    # Emitting after the attempt ended is refused; nothing is appended.
    assert_received {:emitter, _, emit}
    assert {:error, %{code: :attempt_not_running}} = emit.("tokens", %{"text" => "late"})
    assert {:ok, %{entries: []}} = Loom.stream(i, @context, run, after: 3)
  end

  test "a long poll returns as soon as an entry is appended", %{i: i} do
    run = submit(i, "gated", "gated")
    assert_receive {:emitter, worker, _}, 2_000

    reader = Task.async(fn -> Loom.stream(i, @context, run, wait_ms: 5_000) end)
    Process.sleep(150)
    started = System.monotonic_time(:millisecond)
    send(worker, :next)
    {:ok, page} = Task.await(reader, 6_000)
    assert texts(page) == ["Hel"]
    assert System.monotonic_time(:millisecond) - started < 2_000

    send(worker, :next)
    send(worker, :next)
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed)
  end

  test "reading needs current read authority", %{i: i} do
    run = submit(i, "denied", "plain")
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed)

    assert {:error, %{code: code}} =
             Loom.stream(i, put_in(@context, [:actor, :authority_ref], "none"), run)

    assert code in [:forbidden, :not_found]
  end
end
