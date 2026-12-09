# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomMemoryTest do
  # Keyed durable state: journaled code reads and writes memory that outlives runs.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      {:ok, %{"value" => before}} = Loom.Journal.get_memory(options, "before", "profiles", "u1")

      {:ok, %{"value" => now}} =
        Loom.Journal.update_memory(options, "visit", "profiles", "u1", fn value ->
          # A concurrent writer changes the key between this read and its write.
          case :persistent_term.get(:loom_memory_interfere, nil) do
            nil ->
              :ok

            {instance, context} ->
              :persistent_term.erase(:loom_memory_interfere)
              {:ok, _} = Loom.put_memory(instance, context, "profiles", "u1", %{"visits" => 10})
          end

          Map.update(value || %{}, "visits", 1, &(&1 + 1))
        end)

      if :persistent_term.get(:loom_memory_crash, false) do
        :persistent_term.erase(:loom_memory_crash)
        raise "crash after writing"
      end

      {:ok, claim} =
        Loom.Journal.put_memory(options, "claim", "locks", "u1", envelope.workflow_id,
          expected_revision: 0
        )

      Loom.Operation.result(envelope, :completed, %{
        "before" => before,
        "now" => now,
        "claimed" => claim["written"]
      })
    end
  end

  # Lists a store, waits for a signal, and returns the listing it recorded.
  defmodule Lister do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      {:ok, page} = Loom.Journal.list_memory(options, "page", "notes", prefix: "u1/", limit: 10)
      {:ok, _} = Loom.Journal.wait(options, "hold", "go", 60_000)
      keys = for %{"key" => k} <- page["entries"], do: k

      Loom.Operation.result(envelope, :completed, %{
        "keys" => keys,
        "next" => page["next"] || "none"
      })
    end
  end

  # Lists a whole store, following the cursor, and returns what each entry held.
  defmodule Reader do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      Loom.Operation.result(envelope, :completed, %{"read" => read(options, nil, 1)})
    end

    defp read(options, cursor, n) do
      opts = if cursor, do: [after: cursor], else: []
      {:ok, page} = Loom.Journal.list_memory(options, "page-#{n}", "big", opts)

      rows =
        for %{"key" => k, "value" => v} = e <- page["entries"],
            do: [k, if(is_binary(v), do: byte_size(v), else: 0), e["value_omitted"] == true]

      if page["next"], do: rows ++ read(options, page["next"], n + 1), else: rows
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "memory"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  setup do
    on_exit(fn ->
      :persistent_term.erase(:loom_memory_crash)
      :persistent_term.erase(:loom_memory_interfere)
    end)

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"agent", "1"} => %{module: Agent, options: %{}, effect: :read_only, journaled: true},
           {"lister", "1"} => %{module: Lister, options: %{}, effect: :read_only, journaled: true},
           {"reader", "1"} => %{module: Reader, options: %{}, effect: :read_only, journaled: true}
         }}
      )

    %{i: i}
  end

  defp run(i, id, op \\ "agent") do
    d =
      Loom.Workflow.new("memory",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 4,
          max_attempts: 4,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("agent", op, "1")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, %{}))

    if op == "lister", do: hold_then_go(i, run)

    case Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000) do
      {:ok, done} ->
        {run, hd(done.steps).output}

      other ->
        {:ok, got} = Loom.get(i, @context, run)
        {:ok, journal} = Loom.journal(i, @context, run, "agent")
        flunk("run did not complete: #{inspect({other, got.steps, journal}, limit: :infinity)}")
    end
  end

  test "memory outlives runs, and a retried attempt does not write again", %{i: i} do
    :persistent_term.put(:loom_memory_crash, true)
    {first, output} = run(i, "first")
    assert output == %{"before" => :null, "now" => %{"visits" => 1}, "claimed" => true}

    # The crashed attempt had written; its retry got the recorded results back.
    assert {:ok, %{value: %{"visits" => 1}, revision: r1, updated_by: by}} =
             Loom.get_memory(i, @context, "profiles", "u1")

    assert by == %{workflow_id: first, step_id: "agent"}

    {_, output} = run(i, "second")

    assert output == %{
             "before" => %{"visits" => 1},
             "now" => %{"visits" => 2},
             "claimed" => false
           }

    assert {:ok, %{revision: r2}} = Loom.get_memory(i, @context, "profiles", "u1")
    assert r2 > r1

    assert {:ok, %{value: ^first}} = Loom.get_memory(i, @context, "locks", "u1")

    # A rewound run reads memory afresh and writes its new value.
    {:ok, %{workflow_id: again}} =
      Loom.rewind(i, @context, %{
        schema_version: 1,
        command_id: "again",
        workflow_id: first,
        step_id: "agent"
      })

    {:ok, done} = Loom.Testing.await_status(i, @context, again, :completed, timeout: 10_000)
    assert %{"before" => %{"visits" => 2}, "now" => %{"visits" => 3}} = hd(done.steps).output
  end

  test "update_memory reads again when another writer got there first", %{i: i} do
    :persistent_term.put(:loom_memory_interfere, {i, @context})
    {run, output} = run(i, "contended")
    assert output["now"] == %{"visits" => 11}

    {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "agent")
    puts = for %{key: "visit:put:" <> _, result: r} <- entries, do: r["written"]
    assert puts == [false, true]
  end

  test "hosts read, write and delete memory with revisions", %{i: i} do
    assert {:ok, %{value: :null, revision: 0}} = Loom.get_memory(i, @context, "notes", "k")

    assert {:error, %{code: :stale_revision}} =
             Loom.put_memory(i, @context, "notes", "k", %{"a" => 1}, expected_revision: 3)

    assert {:ok, %{written: true, revision: r}} =
             Loom.put_memory(i, @context, "notes", "k", %{"a" => 1}, expected_revision: 0)

    assert {:error, %{code: :stale_revision}} =
             Loom.put_memory(i, @context, "notes", "k", %{"a" => 2}, expected_revision: 0)

    assert {:ok, %{written: true, revision: r2}} =
             Loom.put_memory(i, @context, "notes", "k", %{"a" => 2}, expected_revision: r)

    assert {:ok, %{value: %{"a" => 2}, updated_by: %{actor_id: "user"}}} =
             Loom.get_memory(i, @context, "notes", "k")

    # Another scope does not see it.
    other = put_in(@context, [:scope, :tenant], "other")
    assert {:ok, %{revision: 0}} = Loom.get_memory(i, other, "notes", "k")

    assert {:error, %{code: :stale_revision}} =
             Loom.delete_memory(i, @context, "notes", "k", expected_revision: r)

    assert {:ok, %{deleted: true}} =
             Loom.delete_memory(i, @context, "notes", "k", expected_revision: r2)

    assert {:ok, %{deleted: false}} = Loom.delete_memory(i, @context, "notes", "k")

    # Revisions are never reused, even after a delete.
    assert {:ok, %{revision: r3}} = Loom.put_memory(i, @context, "notes", "k", 1)
    assert r3 > r2

    big = String.duplicate("x", 70_000)

    assert {:error, %{code: :memory_value_too_large}} =
             Loom.put_memory(i, @context, "notes", "k", big)
  end

  defp hold_then_go(i, run) do
    s =
      Enum.find_value(1..400, fn _ ->
        {:ok, s} = Loom.get(i, @context, run)
        (hd(s.steps).status == :waiting_signal && s) || (Process.sleep(25) && nil)
      end)

    # Written while the step waits: the recorded listing does not change.
    {:ok, _} = Loom.put_memory(i, @context, "notes", "u1/0-late", 0)

    {:ok, _} =
      Loom.signal(i, @context, %{
        schema_version: 1,
        command_id: "go-#{run}",
        workflow_id: run,
        expected_revision: s.revision,
        step_id: "agent",
        signal_name: "go",
        value: :null
      })
  end

  test "keys list by prefix in key order, a page at a time", %{i: i} do
    for k <- ["u1/c", "u1/a", "u2/a", "u1/b"],
        do: {:ok, _} = Loom.put_memory(i, @context, "notes", k, k)

    assert {:ok,
            %{entries: [%{"key" => "u1/a", "value" => "u1/a"}, %{"key" => "u1/b"}], next: "u1/b"}} =
             Loom.list_memory(i, @context, "notes", prefix: "u1/", limit: 2)

    assert {:ok, %{entries: [%{"key" => "u1/c"}], next: :null}} =
             Loom.list_memory(i, @context, "notes", prefix: "u1/", after: "u1/b", limit: 2)

    assert {:ok, %{entries: all}} = Loom.list_memory(i, @context, "notes")
    assert Enum.map(all, & &1["key"]) == ["u1/a", "u1/b", "u1/c", "u2/a"]

    # In code, the listing is recorded: the key written while the step waited is
    # not in it, though it sorts first.
    {_, output} = run(i, "lister", "lister")
    assert output == %{"keys" => ["u1/a", "u1/b", "u1/c"], "next" => "none"}
  end

  test "a listing goes on past expired keys", %{i: i} do
    for n <- 1..5, do: {:ok, _} = Loom.put_memory(i, @context, "mixed", "a#{n}", n, ttl_ms: 1_000)
    for n <- 1..3, do: {:ok, _} = Loom.put_memory(i, @context, "mixed", "b#{n}", n)
    Process.sleep(1_100)

    assert {:ok, %{entries: [%{"key" => "b1"}, %{"key" => "b2"}], next: "b2"}} =
             Loom.list_memory(i, @context, "mixed", limit: 2)

    assert {:ok, %{entries: [%{"key" => "b3"}], next: :null}} =
             Loom.list_memory(i, @context, "mixed", limit: 2, after: "b2")
  end

  test "expired keys are all swept, however many", %{i: i} do
    for n <- 1..1_100,
        do: {:ok, _} = Loom.put_memory(i, @context, "burst", "k#{n}", n, ttl_ms: 1_000)

    options = :loom_instance.options(i)
    store = :loom_services.store(options)

    due = fn ->
      length(:loom_store.memory_expired(store, :os.system_time(:millisecond), 2_000))
    end

    Process.sleep(1_100)

    # The instance's own service, its sweep due now: no minute between batches.
    service = :loom_services.resolve(options.notification_server)
    :sys.replace_state(service, &Map.put(&1, :memory_swept, 0))
    send(service, :poll)

    assert Enum.any?(1..400, fn _ -> due.() == 0 || (Process.sleep(25) && false) end)
  end

  test "a value too large for a recorded listing is named, not skipped", %{i: i} do
    # 65,536 bytes of JSON: the largest value memory takes.
    {:ok, _} = Loom.put_memory(i, @context, "big", "a", "small")
    {:ok, _} = Loom.put_memory(i, @context, "big", "b", String.duplicate("x", 65_534))
    {:ok, _} = Loom.put_memory(i, @context, "big", "c", "small")

    {_, output} = run(i, "reader", "reader")
    assert output["read"] == [["a", 5, false], ["b", 0, true], ["c", 5, false]]
  end

  test "a key with a ttl reads as absent once due, and the sweep removes it", %{i: i} do
    {:ok, _} = Loom.put_memory(i, @context, "session", "s1", %{"turns" => 3}, ttl_ms: 1_000)
    {:ok, _} = Loom.put_memory(i, @context, "session", "keep", 1)

    assert {:ok, %{value: %{"turns" => 3}, expires_at_unix_ms: at}} =
             Loom.get_memory(i, @context, "session", "s1")

    assert is_integer(at)
    Process.sleep(1_100)
    assert {:ok, %{revision: 0, value: :null}} = Loom.get_memory(i, @context, "session", "s1")
    assert {:ok, %{entries: [%{"key" => "keep"}]}} = Loom.list_memory(i, @context, "session")

    assert :loom_memory.sweep(:loom_instance.options(i)) >= 1
    assert :loom_memory.sweep(:loom_instance.options(i)) == 0

    # Written again without a ttl, it stays; an expired key counts as absent.
    assert {:ok, %{written: true}} =
             Loom.put_memory(i, @context, "session", "s1", 2, expected_revision: 0)

    assert {:ok, %{expires_at_unix_ms: :null}} = Loom.get_memory(i, @context, "session", "s1")

    # An expired scope's memory goes with it (loom_retirement), counters included.
    assert :loom_memory.forget(:loom_services.store(:loom_instance.options(i)), @context.scope) >=
             3

    assert {:ok, %{entries: []}} = Loom.list_memory(i, @context, "session")
  end
end
