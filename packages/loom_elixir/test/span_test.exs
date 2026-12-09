# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.SpanTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(action, _, _, %{table: table}),
      do: if(:ets.member(table, action), do: :deny, else: :allow)
  end

  defmodule Redactor do
    def redact(%{metadata: %{"loom_span" => %{"name" => "withhold"}}}, _), do: :drop

    def redact(%{metadata: %{"loom_span" => %{"name" => "secret"} = s}} = r, _),
      do: {:ok, %{r | metadata: %{"loom_span" => %{s | "name" => "[REDACTED]"}}}}

    def redact(record, _), do: {:ok, record}
  end

  defmodule Operation do
    def execute(envelope, %{owner: owner} = options) do
      if envelope.operation == "fixture.draft" do
        send(owner, {:worker, self(), envelope.attempt_id, options})
        loop(options)
      end

      Loom.Operation.result(envelope, :completed, %{})
    end

    defp loop(options) do
      receive do
        {:call, from, fun} ->
          send(from, {:result, fun.(options)})
          loop(options)

        :finish ->
          :ok
      end
    end
  end

  setup do
    table = :ets.new(:span_policy, [:public])
    entry = %{module: Operation, options: %{owner: self()}, effect: :read_only}

    instance =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{table: table}},
         activity: %{module: Redactor, options: %{}},
         operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}}
      )

    context = %{
      schema_version: 1,
      scope: %{application: "span-test", tenant: "t", resource: "r"},
      actor: %{id: "operator", authority_ref: "grant"}
    }

    token = "span-test-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        instance,
        context,
        Loom.Workflow.submission(Loom.Testing.fixture(), token, token, %{})
      )

    assert_receive {:worker, worker, attempt, options}, 5000

    %{
      i: instance,
      c: context,
      id: id,
      worker: worker,
      attempt: attempt,
      options: options,
      table: table
    }
  end

  defp call(worker, fun) do
    send(worker, {:call, self(), fun})

    receive do
      {:result, value} -> value
    after
      15000 -> flunk("span worker timed out")
    end
  end

  defp page(t, opts \\ []), do: Loom.spans(t.i, t.c, t.id, "draft", t.attempt, opts)

  test "explicit overlapping calls survive log eviction and preserve immutable identities", t do
    assert {:error, %{code: :forbidden}} = Loom.Span.start(t.options, :model, "wrong process")
    {:ok, parent} = call(t.worker, &Loom.Span.start(&1, :model, "secret"))
    {:ok, child} = call(t.worker, &Loom.Span.start(&1, :tool, "lookup", parent: parent))
    {:ok, other} = call(t.worker, &Loom.Span.start(&1, :tool, "parallel", parent: parent))

    final = %{
      child.report
      | "status" => "failed",
        "finished_at_unix_ms" => System.system_time(:millisecond)
    }

    assert {:ok, _} = call(t.worker, &Loom.Span.report(&1, final))
    assert {:ok, _} = call(t.worker, &Loom.Span.report(&1, final))

    assert {:error, %{code: :span_conflict}} =
             call(t.worker, &Loom.Span.report(&1, %{final | "name" => "changed"}))

    assert {:ok, _} = call(t.worker, &Loom.Span.finish(&1, other))
    assert {:ok, _} = call(t.worker, &Loom.Span.finish(&1, parent))

    call(t.worker, fn o ->
      for _ <- 1..70,
          do: Loom.Activity.emit(o, %{schema_version: 1, kind: :log, level: :info, text: "noise"})
    end)

    assert {:ok, %{total_spans: 3, spans: [p], has_more: true, next_cursor: 1}} =
             page(t, limit: 1)

    assert p.name == "[REDACTED]" and p.parent_span_id == :null
    assert {:ok, %{spans: [a, b], has_more: false}} = page(t, after_sequence: 1)
    assert a.parent_span_id == p.span_id and b.parent_span_id == p.span_id
    assert a.status == "failed" and a.depth == 1

    assert a.started_at_unix_ms <= b.started_at_unix_ms and
             a.finished_at_unix_ms >= b.started_at_unix_ms

    assert {:ok, %{entries: entries, gap: true}} =
             Loom.activity(t.i, t.c, t.id, "draft", t.attempt)

    refute Enum.any?(entries, &Map.has_key?(Map.get(&1, :metadata, %{}), "loom_span"))
    send(t.worker, :finish)
    {:ok, _} = Loom.Testing.await_status(t.i, t.c, t.id, :waiting_for_approval)
    assert {:ok, %{total_spans: 3}} = page(t)
    assert {:error, %{code: :forbidden}} = Loom.Span.finish(t.options, parent)
  end

  test "scope, authorization and bounded query validation", t do
    assert {:error, %{code: :not_found}} = Loom.spans(t.i, t.c, t.id, "review", t.attempt)

    assert {:error, %{code: :not_found}} =
             Loom.spans(t.i, put_in(t.c, [:scope, :tenant], "other"), t.id, "draft", t.attempt)

    for opts <- [[limit: 65], [after_sequence: -1], [unknown: true]],
        do: assert({:error, %{code: :invalid_input}} = page(t, opts))

    :ets.insert(t.table, {:activity_append, :deny})
    assert {:error, %{code: :forbidden}} = call(t.worker, &Loom.Span.start(&1, :tool, "denied"))
    :ets.delete(t.table, :activity_append)
    :ets.insert(t.table, {:read, :deny})
    assert {:error, %{code: :forbidden}} = page(t)
  end

  test "redaction, absent parents, incomplete and reversed timestamps stay explicit", t do
    assert {:error, %{code: :span_withheld}} =
             call(t.worker, &Loom.Span.start(&1, :tool, "withhold"))

    {:ok, span} = call(t.worker, &Loom.Span.start(&1, :model, "incomplete"))
    orphan = %{span.report | "span_id" => "orphan", "parent_span_id" => "absent"}

    assert {:error, %{code: :span_parent_unavailable}} =
             call(t.worker, &Loom.Span.report(&1, orphan))

    assert {:error, %{code: :invalid_span}} =
             call(t.worker, &Loom.Span.report(&1, Map.put(span.report, "arguments", "secret")))

    # Native validation also protects producers that bypass the helper.
    assert {:error, %{code: :invalid_span}} =
             call(t.worker, fn options ->
               Loom.Activity.emit(options, %{
                 schema_version: 1,
                 kind: :event,
                 level: :info,
                 text: "bad span",
                 metadata: %{"loom_span" => Map.put(span.report, "arguments", "secret")}
               })
             end)

    assert {:error, %{code: :activity_disabled}} = Loom.Span.start(%{}, :tool, "disabled")

    reversed = %{
      span.report
      | "span_id" => "reversed",
        "status" => "completed",
        "finished_at_unix_ms" => span.report["started_at_unix_ms"] - 1
    }

    assert {:ok, _} = call(t.worker, &Loom.Span.report(&1, reversed))
    assert {:ok, %{spans: [open, invalid]}} = page(t)

    assert open.finished_at_unix_ms == :null and open.duration_ms == :null and
             invalid.duration_ms == :null

    send(t.worker, :finish)
    {:ok, _} = Loom.Testing.await_status(t.i, t.c, t.id, :waiting_for_approval)
    assert {:ok, %{spans: [%{status: "running", finished_at_unix_ms: :null}, _]}} = page(t)
  end

  test "span count and parent depth are bounded without evicting accepted records", t do
    chain =
      Enum.reduce(0..8, nil, fn _, parent ->
        {:ok, next} = call(t.worker, &Loom.Span.start(&1, :tool, "nested", parent: parent))
        next
      end)

    assert {:error, %{code: :span_depth_exceeded}} =
             call(t.worker, &Loom.Span.start(&1, :tool, "deep", parent: chain))

    for _ <- 10..64, do: assert({:ok, _} = call(t.worker, &Loom.Span.start(&1, :tool, "bounded")))

    assert {:error, %{code: :span_limit_reached}} =
             call(t.worker, &Loom.Span.start(&1, :tool, "extra"))

    assert {:ok, %{total_spans: 64, span_limit_reached: true, has_more: false}} = page(t)
    assert {:ok, %{cursor_ahead: true, spans: []}} = page(t, after_sequence: 65)
    assert {:ok, _} = call(t.worker, &Loom.Span.finish(&1, chain))
  end
end
