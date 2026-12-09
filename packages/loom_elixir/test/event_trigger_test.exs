# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomEventTriggerTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(:publish_event, %{actor: %{id: "silent"}}, _, _), do: :deny
    def authorize(_, %{actor: %{authority_ref: "grant"}}, _, _), do: :allow
    def authorize(_, _, _, _), do: :deny
  end

  defmodule Echo do
    @behaviour Loom.Operation
    def execute(envelope, _),
      do: Loom.Operation.result(envelope, :completed, envelope.input["workflow"])
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "events"},
    actor: %{id: "owner", authority_ref: "grant"}
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{{"fixture.echo", "1"} => %{module: Echo, options: %{}, effect: :read_only}}}
      )

    %{i: i}
  end

  defp definition(name) do
    Loom.Workflow.new(name,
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
    |> Loom.Workflow.operation("echo", "fixture.echo", "1")
  end

  defp trigger(i, id, type, name, options \\ []) do
    command =
      Loom.EventTrigger.create(
        definition(name),
        id,
        "create-#{id}",
        type,
        [reason: "test"] ++ options
      )

    Loom.create_event_trigger(i, @context, command)
  end

  defp publish(i, id, type, payload, context \\ @context),
    do: Loom.publish_event(i, context, %{event_id: id, type: type, payload: payload})

  defp flush_loop(registry, options, parent) do
    :loom_event_batch.flush_due(registry, options)

    receive do
      :stop -> send(parent, :stopped)
    after
      0 -> flush_loop(registry, options, parent)
    end
  end

  defp by_trigger(runs), do: Map.new(runs, &{&1.trigger_id, &1})

  test "matching triggers start one run each; republishing returns the same runs", %{i: i} do
    gold = Loom.EventTrigger.filter(["customer", "tier"], "gold")

    {:ok, _} =
      trigger(i, "gold-welcome", "order.paid", "welcome",
        filter: [gold],
        input: %{"gift" => true}
      )

    {:ok, _} = trigger(i, "receipt", "order.paid", "receipt")
    {:ok, _} = trigger(i, "refund", "order.refunded", "refund")

    paid = %{"order" => 7, "customer" => %{"tier" => "gold"}}
    {:ok, reply} = publish(i, "evt-1", "order.paid", paid)
    runs = by_trigger(reply.runs)
    assert Map.keys(runs) |> Enum.sort() == ["gold-welcome", "receipt"]
    assert Enum.all?(reply.runs, &(&1.status == :accepted))

    {:ok, done} =
      Loom.Testing.await_status(i, @context, runs["gold-welcome"].workflow_id, :completed)

    assert hd(done.steps).output == %{
             "event" => %{"id" => "evt-1", "type" => "order.paid", "payload" => paid},
             "trigger_id" => "gold-welcome",
             "params" => %{"gift" => true}
           }

    # Same event again: the same runs, nothing new.
    {:ok, again} = publish(i, "evt-1", "order.paid", paid)

    assert by_trigger(again.runs) |> Map.new(fn {k, v} -> {k, v.workflow_id} end) ==
             Map.new(runs, fn {k, v} -> {k, v.workflow_id} end)

    # Same event ID with a different payload is a conflict for every matching trigger.
    {:ok, conflict} = publish(i, "evt-1", "order.paid", %{paid | "order" => 8})

    assert Enum.all?(
             conflict.runs,
             &(&1.status == :rejected and &1.reason == :idempotency_conflict)
           )

    {:ok, silver} = publish(i, "evt-2", "order.paid", %{"customer" => %{"tier" => "silver"}})
    assert Enum.map(silver.runs, & &1.trigger_id) == ["receipt"]

    {:ok, other} = publish(i, "evt-3", "user.created", %{})
    assert other.runs == []
  end

  test "disabled triggers start nothing and changes are revision-checked", %{i: i} do
    {:ok, created} = trigger(i, "t1", "ping", "pinged")
    assert {:ok, ^created} = trigger(i, "t1", "ping", "pinged")
    assert {:error, %{code: :idempotency_conflict}} = trigger(i, "t1", "ping", "different")

    off = Loom.EventTrigger.change(created, "off", false, "maintenance")
    {:ok, disabled} = Loom.set_event_trigger(i, @context, off)
    assert disabled.enabled == false and disabled.revision == 2

    assert {:error, %{code: :stale_revision}} =
             Loom.set_event_trigger(i, @context, %{off | command_id: "late"})

    assert {:ok, %{runs: []}} = publish(i, "e1", "ping", %{})

    assert {:ok,
            %{event_triggers: [%{trigger_id: "t1", enabled: false, owner_actor_id: "owner"}]}} =
             Loom.event_triggers(i, @context)

    assert {:error, %{code: :event_trigger_exists}} =
             Loom.create_event_trigger(
               i,
               @context,
               Loom.EventTrigger.create(definition("x"), "t1", "another", "ping", reason: "dup")
             )
  end

  test "runs honour definition pauses and publishers need their own authority", %{i: i} do
    {:ok, _} = trigger(i, "held", "ping", "paused-flow")

    {:ok, _} =
      Loom.set_definition_pause(i, @context, %{
        command_id: "pause",
        name: "paused-flow",
        expected_revision: 0,
        paused: true,
        reason: "incident"
      })

    {:ok, %{runs: [run]}} = publish(i, "e1", "ping", %{})
    assert {:ok, %{status: :held}} = Loom.get(i, @context, run.workflow_id)

    assert {:error, %{code: :forbidden}} =
             publish(i, "e2", "ping", %{}, put_in(@context, [:actor, :id], "silent"))
  end

  test "batched triggers start one run per full or timed-out batch, per key", %{i: i} do
    {:ok, created} =
      trigger(i, "digest", "comment.added", "digest",
        batch: %{max_size: 3, timeout_ms: 1000, key: ["post"]}
      )

    assert created.batch == %{max_size: 3, timeout_ms: 1000, key: ["post"]}

    for {id, post} <- [{"c1", "a"}, {"c2", "a"}, {"c3", "b"}] do
      {:ok, %{runs: [%{status: :batched, workflow_id: :null}]}} =
        publish(i, id, "comment.added", %{"post" => post})
    end

    # Republishing an event already batched adds nothing.
    {:ok, %{runs: [%{status: :batched, duplicate: true}]}} =
      publish(i, "c2", "comment.added", %{"post" => "a"})

    # The third event for post "a" fills its batch: one run with all three.
    {:ok, %{runs: [%{status: :accepted, workflow_id: full, batch_size: 3}]}} =
      publish(i, "c4", "comment.added", %{"post" => "a"})

    {:ok, done} = Loom.Testing.await_status(i, @context, full, :completed)
    output = hd(done.steps).output
    assert Enum.map(output["events"], & &1["id"]) == ["c1", "c2", "c4"]
    assert output["batch"] == %{"key" => "a", "size" => 3}
    assert output["trigger_id"] == "digest"

    # A redelivered event answers with the run its batch started; the same ID
    # with another payload is a conflict, not silently dropped.
    {:ok, %{runs: [%{status: :accepted, workflow_id: ^full, duplicate: true}]}} =
      publish(i, "c1", "comment.added", %{"post" => "a"})

    {:ok, %{runs: [%{status: :rejected, reason: :idempotency_conflict}]}} =
      publish(i, "c1", "comment.added", %{"post" => "a", "edited" => true})

    {:ok, %{runs: [%{status: :rejected, reason: :idempotency_conflict}]}} =
      publish(i, "c3", "comment.added", %{"post" => "b", "edited" => true})

    # Post "b" times out with one event and still starts its run.
    run =
      Enum.find_value(1..100, fn _ ->
        {:ok, %{workflows: runs}} = Loom.list(i, @context, limit: 100)

        Enum.find_value(runs, fn r ->
          r.workflow_id != full and r.name == "digest" and r.workflow_id
        end) || (Process.sleep(50) && nil)
      end) || flunk("timed-out batch never started")

    {:ok, timed} = Loom.Testing.await_status(i, @context, run, :completed)
    assert hd(timed.steps).output["batch"] == %{"key" => "b", "size" => 1}
  end

  test "a batch the flush submits first still answers its publisher with the run", %{i: i} do
    {:ok, _} =
      trigger(i, "each", "tick.added", "each", batch: %{max_size: 1, timeout_ms: 1000})

    options = :loom_instance.options(i)
    {:loom_service, registry, _} = options.job_sup
    parent = self()

    # Flush as fast as possible beside the publisher, so a batch sealed by a
    # publish is often submitted by the flush before the publisher gets to it.
    flushers =
      for _ <- 1..2 do
        spawn_link(fn -> flush_loop(registry, options, parent) end)
      end

    replies =
      for n <- 1..150 do
        {:ok, %{runs: [reply]}} = publish(i, "t#{n}", "tick.added", %{"n" => n})
        reply
      end

    for f <- flushers, do: send(f, :stop)
    for _ <- flushers, do: assert_receive(:stopped, 5_000)

    refute Enum.any?(replies, &(&1.status != :accepted)),
           inspect(Enum.reject(replies, &(&1.status == :accepted)))
  end

  test "a batch trigger remembers its events for 7 days however many follow, then forgets them",
       %{i: i} do
    Loom.Clock.virtual()
    on_exit(fn -> :loom_clock.virtual(false) end)

    {:ok, _} =
      trigger(i, "many", "item.added", "many", batch: %{max_size: 100, timeout_ms: 3_600_000})

    replies =
      for n <- 1..1_100 do
        {:ok, %{runs: [reply]}} = publish(i, "m#{n}", "item.added", %{"n" => n})
        reply
      end

    %{workflow_id: first} = Enum.find(replies, &(&1.status == :accepted))
    assert Enum.count(replies, &(&1.status == :accepted)) == 11

    # 1,099 events later the first one is still known: a redelivery answers with its run.
    again = fn -> publish(i, "m1", "item.added", %{"n" => 1}) end
    {:ok, %{runs: [%{status: :accepted, workflow_id: ^first, duplicate: true}]}} = again.()

    day = 86_400_000
    {:ok, _} = Loom.Clock.advance(6 * day)
    {:ok, %{runs: [%{status: :accepted, workflow_id: ^first, duplicate: true}]}} = again.()

    # Past the window the flush forgets it, and the same ID opens a new batch.
    {:ok, _} = Loom.Clock.advance(2 * day)
    options = :loom_instance.options(i)
    {:loom_service, registry, _} = options.job_sup
    for _ <- 1..3, do: :loom_event_batch.flush_due(registry, options)

    {:ok, %{runs: [reply]}} = again.()
    assert %{status: :batched, batch_size: 1} = reply
    refute Map.has_key?(reply, :duplicate)

    # That batch is a new run, not a replay of the first batch's submission.
    {:ok, _} = Loom.Clock.advance(3_600_000)
    :loom_event_batch.flush_due(registry, options)

    {:ok, %{runs: [%{status: :accepted, workflow_id: second, duplicate: true}]}} = again.()
    assert second != first
    {:ok, done} = Loom.Testing.await_status(i, @context, second, :completed)
    assert hd(done.steps).output["batch"]["size"] == 1
  end

  test "event IDs a batch trigger took before per-event records are still known", %{i: i} do
    {:ok, _} =
      trigger(i, "older", "note.added", "older", batch: %{max_size: 2, timeout_ms: 60_000})

    # The list earlier versions kept: the last 1000 event IDs, nothing else.
    store = :loom_services.store(:loom_instance.options(i))
    legacy = {:event_batch_seen, @context.scope, "older"}

    :ok =
      :loom_store.put(
        store,
        :capacity_controls,
        {:capacity_control, legacy, %{ids: ["n1", "n0"]}}
      )

    {:ok, %{runs: [%{status: :batched, duplicate: true}]}} =
      publish(i, "n1", "note.added", %{"text" => "hello"})

    assert {:error, :not_found} = :loom_store.get(store, :capacity_controls, legacy)

    {:ok, %{runs: [%{status: :batched, duplicate: true}]}} =
      publish(i, "n0", "note.added", %{"text" => "edited"})

    {:ok, %{runs: [%{status: :batched, batch_size: 1}]}} =
      publish(i, "n2", "note.added", %{"text" => "new"})
  end

  test "a timed-out batch starts its run when its timeout passes, not at the next tick", %{i: i} do
    Loom.Clock.virtual()
    on_exit(fn -> :loom_clock.virtual(false) end)

    {:ok, _} =
      trigger(i, "soon", "ping.sent", "soon", batch: %{max_size: 10, timeout_ms: 5_000})

    # The once-a-second tick runs on real time, so only a timer armed for the
    # batch's due time starts it right after the clock passes that time.
    for n <- 1..3 do
      {:ok, %{runs: [%{status: :batched}]}} = publish(i, "p#{n}", "ping.sent", %{"n" => n})
      {:ok, _} = Loom.Clock.advance(5_000)
      started = System.monotonic_time(:millisecond)

      run =
        Enum.find_value(1..60, fn _ ->
          case publish(i, "p#{n}", "ping.sent", %{"n" => n}) do
            {:ok, %{runs: [%{status: :accepted, workflow_id: run}]}} -> run
            _ -> Process.sleep(10) && nil
          end
        end)

      assert run, "batch #{n} did not start"
      assert System.monotonic_time(:millisecond) - started < 300
    end
  end

  test "filters declare exactly one comparison", %{i: i} do
    bad = %{path: ["a"], equals: 1, not_equals: 2}

    assert {:error, %{reason: :choose_one_comparison}} =
             trigger(i, "bad", "ping", "bad", filter: [bad])

    assert {:error, %{reason: :invalid_comparison}} =
             trigger(i, "bad2", "ping", "bad2", filter: [%{path: ["a"], gt: [1]}])
  end

  test "filters compare, test membership, presence, substrings and prefixes", %{i: i} do
    f = &Loom.EventTrigger.filter/3

    {:ok, _} =
      trigger(i, "big-eu", "order.paid", "big-eu",
        filter: [
          f.(["total"], 1000, op: :gte),
          f.(["country"], ["DE", "FR", "IT"], op: :in),
          f.(["email"], "@corp.example", op: :contains),
          f.(["sku"], "PRO-", op: :starts_with),
          f.(["test"], false, op: :exists)
        ]
      )

    order = %{"total" => 1200, "country" => "FR", "email" => "a@corp.example", "sku" => "PRO-7"}

    assert [%{trigger_id: "big-eu", status: :accepted}] =
             publish(i, "b1", "order.paid", order) |> runs()

    for {id, change} <- [
          {"b2", %{"total" => 999}},
          {"b3", %{"country" => "US"}},
          {"b4", %{"email" => "a@home.example"}},
          {"b5", %{"sku" => "LITE-7"}},
          {"b6", %{"test" => true}}
        ] do
      assert [] = publish(i, id, "order.paid", Map.merge(order, change)) |> runs()
    end
  end

  defp runs({:ok, %{runs: runs}}), do: runs
end
