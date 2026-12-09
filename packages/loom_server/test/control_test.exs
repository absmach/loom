# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.ControlTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(action, context, resource, %{table: table}) do
      if :ets.member(table, {context.actor.id, action}) or
           :ets.member(table, {:read, resource[:workflow_id]}),
         do: :deny,
         else: :allow
    end
  end

  defmodule Operation do
    def execute(envelope, _) do
      uncertain =
        envelope.operation == "fixture.draft" and
          envelope.input["workflow"]["mode"] in ["retry", "uncertain"] and
          not Map.has_key?(envelope, :retry_of)

      Loom.Operation.result(envelope, if(uncertain, do: :uncertain, else: :completed), %{
        "value" => "fixture"
      })
    end

    def inspect(envelope, _) do
      outcome =
        if envelope.input["workflow"]["mode"] == "retry", do: :safely_retryable, else: :completed

      Loom.Operation.result(envelope, outcome, %{"value" => "verified"},
        receipt_ref: "fixture-receipt"
      )
    end

    def cancel(envelope, command, %{owner: owner}) do
      send(owner, {:effect_cancel, command.command_id})

      Loom.Operation.result(envelope, :cancelled, %{"stopped" => true},
        receipt_ref: "fixture-stop"
      )
    end
  end

  setup do
    table = :ets.new(:policy, [:public])
    entry = %{module: Operation, options: %{owner: self()}, effect: :read_only}
    definition = Loom.Testing.fixture()
    simple = %{definition | name: "simple", steps: [hd(definition.steps)]}

    options = [
      id: "http-control-#{System.unique_integer([:positive])}",
      name: __MODULE__.Instance,
      storage: Loom.ServerTestStorage.storage(),
      authorization: %{module: Policy, options: %{table: table}},
      operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}
    ]

    start_supervised!({Loom, options})

    config = [
      instance: __MODULE__.Instance,
      workflows: %{{"draft-review", "1"} => definition, {"simple", "1"} => simple},
      authenticate: fn token ->
        if token in ["a", "b", "reader"],
          do:
            {:ok, %{context: context(token), workflows: [{"draft-review", "1"}, {"simple", "1"}]}},
          else: :error
      end
    ]

    server = start_supervised!({Loom.Server, config ++ [http: [port: 0]]})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    %{
      client: %{url: "http://127.0.0.1:#{port}", token: "a"},
      table: table,
      options: options,
      config: config
    }
  end

  test "discovery filters, session correlation, cursors and authority cross HTTP", t do
    session = %{"namespace" => "chat", "id" => "conversation"}

    ids =
      for id <- ["first", "second"] do
        {:ok, %{"workflow_id" => run}} =
          Loom.Client.submit(t.client, Map.put(submission(id), "session", session))

        await_status(run, :waiting_for_approval)
        run
      end

    {:ok, %{"workflow_id" => foreign}} =
      Loom.Client.submit(%{t.client | token: "b"}, submission("foreign"))

    assert {:ok, %{"total_runs" => 2}} = Loom.Client.sessions(t.client)
    assert {:ok, page} = Loom.Client.sessions(t.client, session: session, limit: 1)
    assert length(page["workflows"]) == 1

    assert {:ok, next} =
             Loom.Client.sessions(t.client,
               session: session,
               limit: 1,
               cursor: page["next_cursor"]
             )

    assert Enum.sort(Enum.map(page["workflows"] ++ next["workflows"], & &1["workflow_id"])) ==
             Enum.sort(ids)

    assert {:error, %{status: 404}} =
             Loom.Client.sessions(%{t.client | token: "b"},
               session: session,
               limit: 1,
               cursor: page["next_cursor"]
             )

    range = [
      created_from_unix_ms: 0,
      created_before_unix_ms: System.system_time(:millisecond) + 1000
    ]

    assert {:ok, %{"total" => 2}} = Loom.Client.aggregate(t.client, range)

    assert {:ok, %{"matching_issues" => 2}} =
             Loom.Client.attention(t.client, kind: :approval_needed)

    assert {:ok, feed} = Loom.Client.event_feed(t.client, type: "workflow_submitted", limit: 1)
    assert length(feed["entries"]) == 1
    refute hd(feed["entries"])["workflow_id"] == foreign
    assert {:ok, events} = Loom.Client.events(t.client, hd(ids), types: ["workflow_submitted"])
    assert length(events["events"]) == 1
    assert hd(events["events"])["type"] == "workflow_submitted"
    assert {:ok, %{"entries" => []}} = Loom.Client.scheduled_runs(t.client)
    now = System.system_time(:millisecond)
    history = [from_unix_ms: now - 60_000, before_unix_ms: now + 1000, bucket_ms: 60_000]
    assert {:ok, _} = Loom.Client.history(t.client, history)
    :ets.insert(t.table, {{"a", :list}, true})

    for {method, opts} <- [
          sessions: [],
          aggregate: range,
          attention: [],
          event_feed: [],
          scheduled_runs: [],
          history: history
        ] do
      assert {:error, %{status: 403}} = apply(Loom.Client, method, [t.client, opts])
    end
  end

  test "correlation requires separate authority and contributes to submit identity", t do
    command =
      Map.put(submission("correlated"), "session", %{"namespace" => "chat", "id" => "one"})

    :ets.insert(t.table, {{"a", :correlate_session}, true})
    assert {:error, %{status: 403}} = Loom.Client.submit(t.client, command)
    :ets.delete(t.table, {"a", :correlate_session})
    assert {:ok, receipt} = Loom.Client.submit(t.client, command)
    assert {:ok, ^receipt} = Loom.Client.submit(t.client, command)

    assert {:error, %{status: 409}} =
             Loom.Client.submit(t.client, put_in(command, ["session", "id"], "two"))

    assert {:error, %{status: 422}} = Loom.Client.sessions(t.client, session: %{"id" => "one"})

    assert {:error, %{status: 422}} =
             Loom.Client.events(t.client, receipt["workflow_id"], types: [])
  end

  test "reconcile only verifies; explicit retry preserves safety, revisions and receipts", t do
    run = submit_run(t, "retry", "retry")
    id = run["workflow_id"]
    command = attempt_command(run, "inspect")

    assert {:error, %{status: 422}} =
             Loom.Client.retry(t.client, id, %{command | "command_id" => "too-soon"})

    assert {:error, %{status: 404}} = Loom.Client.reconcile(%{t.client | token: "b"}, id, command)
    assert {:ok, receipt} = Loom.Client.reconcile(t.client, id, command)
    assert {:ok, ^receipt} = Loom.Client.reconcile(t.client, id, command)
    ready = await_run(t, id, & &1["continuation"]["retry"]["eligible"])
    assert ready["status"] == "suspended"
    retry = attempt_command(ready, "retry-now")
    :ets.insert(t.table, {{"a", :retry}, true})
    assert {:error, %{status: 403}} = Loom.Client.retry(t.client, id, retry)
    :ets.delete(t.table, {"a", :retry})

    assert {:error, %{status: 409}} =
             Loom.Client.retry(t.client, id, %{retry | "expected_revision" => 0})

    assert {:ok, retried} = Loom.Client.retry(t.client, id, retry)
    assert {:ok, ^retried} = Loom.Client.retry(t.client, id, retry)
    finished = await_status(id, :waiting_for_approval)
    assert hd(finished["steps"])["attempt_count"] == 2
    assert finished["deadline_at_unix_ms"] == run["deadline_at_unix_ms"]
  end

  test "resume and external cancellation have distinct explicit receipts", t do
    run = submit_run(t, "resume", "uncertain")
    id = run["workflow_id"]
    assert {:ok, _} = Loom.Client.reconcile(t.client, id, attempt_command(run, "inspect"))
    ready = await_run(t, id, & &1["continuation"]["eligible"])
    command = %{"command_id" => "resume", "expected_revision" => ready["revision"]}
    assert {:ok, receipt} = Loom.Client.resume(t.client, id, command)
    assert {:ok, ^receipt} = Loom.Client.resume(t.client, id, command)
    await_status(id, :waiting_for_approval)
    stopped = submit_run(t, "stop", "uncertain")
    stop = attempt_command(stopped, "stop-effect")
    assert {:ok, cancelled} = Loom.Client.cancel_effect(t.client, stopped["workflow_id"], stop)
    assert_receive {:effect_cancel, "stop-effect"}, 5000
    assert {:ok, ^cancelled} = Loom.Client.cancel_effect(t.client, stopped["workflow_id"], stop)
    refute_received {:effect_cancel, "stop-effect"}

    assert {:error, %{status: 409}} =
             Loom.Client.reconcile(t.client, stopped["workflow_id"], stop)
  end

  test "delayed retries can be cancelled without rearming on replay", t do
    ready = retry_ready(t, "delayed")
    id = ready["workflow_id"]

    schedule =
      Map.put(
        attempt_command(ready, "later"),
        "not_before_unix_ms",
        System.system_time(:millisecond) + 30_000
      )

    assert {:ok, receipt} = Loom.Client.schedule_retry(t.client, id, schedule)
    assert {:ok, ^receipt} = Loom.Client.schedule_retry(t.client, id, schedule)
    assert {:ok, %{"entries" => [_]}} = Loom.Client.scheduled_runs(t.client)
    {:ok, current} = Loom.Client.get(t.client, id)

    cancel = %{
      "command_id" => "cancel-later",
      "expected_revision" => current["revision"],
      "schedule_command_id" => "later"
    }

    assert {:ok, cancelled} = Loom.Client.cancel_retry(t.client, id, cancel)
    assert {:ok, ^cancelled} = Loom.Client.cancel_retry(t.client, id, cancel)
    assert {:ok, ^receipt} = Loom.Client.schedule_retry(t.client, id, schedule)
    assert {:ok, current} = Loom.Client.get(t.client, id)
    assert current["continuation"]["retry_schedule"]["status"] == "cancelled"
  end

  test "bulk commands preserve per-item receipts and current read authority", t do
    runs = for id <- ["cancel-one", "cancel-two"], do: submit_run(t, id)

    targets =
      Enum.map(
        runs,
        &(Map.take(&1, ["workflow_id", "revision"])
          |> Map.put("expected_revision", &1["revision"])
          |> Map.delete("revision"))
      )

    command = %{"command_id" => "bulk-cancel", "reason" => "reviewed", "targets" => targets}
    assert {:ok, receipt} = Loom.Client.bulk_cancel(t.client, command)
    assert receipt["counts"]["accepted"] == 2
    assert {:ok, ^receipt} = Loom.Client.bulk_result(t.client, "bulk-cancel")

    assert {:ok, ^receipt} =
             Loom.Client.bulk_cancel(t.client, %{command | "targets" => Enum.reverse(targets)})

    assert {:error, %{status: 409}} =
             Loom.Client.bulk_cancel(t.client, %{command | "reason" => "changed"})

    for token <- ["b", "reader"],
        do:
          assert(
            {:error, %{status: 404}} =
              Loom.Client.bulk_result(%{t.client | token: token}, "bulk-cancel")
          )

    :ets.insert(t.table, {{:read, hd(runs)["workflow_id"]}, true})
    assert {:ok, hidden} = Loom.Client.bulk_result(t.client, "bulk-cancel")
    assert hidden["counts"]["withheld"] == 1

    retry_targets =
      for name <- ["retry-one", "retry-two"] do
        run = retry_ready(t, name)

        attempt_command(run, "unused")
        |> Map.delete("command_id")
        |> Map.put("workflow_id", run["workflow_id"])
      end

    retry = %{"command_id" => "bulk-retry", "reason" => "reviewed", "targets" => retry_targets}
    assert {:ok, retried} = Loom.Client.bulk_retry(t.client, retry)
    assert retried["counts"]["accepted"] == 2
    assert {:ok, ^retried} = Loom.Client.bulk_result(t.client, "bulk-retry")
    for target <- retry_targets, do: await_status(target["workflow_id"], :waiting_for_approval)
  end

  test "bulk commands select their runs by a search, after a preview", t do
    # Unique host run IDs keep other runs in the scope out of the search.
    tag = "picked-#{System.unique_integer([:positive])}"
    retry = for n <- 1..2, do: retry_ready(t, "#{tag}-r#{n}")
    waiting = for n <- 1..2, do: submit_run(t, "#{tag}-c#{n}")
    selection = %{"search" => tag, "status" => "suspended"}

    assert {:ok, %{"matched" => 2, "eligible" => 2, "sample" => sample}} =
             Loom.Client.bulk_preview(t.client, %{
               "operation" => "retry",
               "selection" => selection
             })

    assert Enum.sort(Enum.map(sample, & &1["workflow_id"])) ==
             Enum.sort(Enum.map(retry, & &1["workflow_id"]))

    command = %{
      "command_id" => tag <> "-retry",
      "reason" => "inspected",
      "operation" => "retry",
      "selection" => selection
    }

    assert {:ok, retried} = Loom.Client.bulk_select(t.client, command)
    assert retried["counts"]["accepted"] == 2 and retried["operation"] == "retry"
    assert retried["selection"] == selection
    assert {:ok, ^retried} = Loom.Client.bulk_result(t.client, tag <> "-retry")
    for run <- retry, do: await_status(run["workflow_id"], :waiting_for_approval)

    assert {:error, %{status: 409}} =
             Loom.Client.bulk_select(t.client, %{command | "reason" => "changed"})

    # Every run of the search waits for approval now; cancel them all.
    cancel = %{command | "command_id" => tag <> "-cancel", "operation" => "cancel"}

    assert {:ok, cancelled} =
             Loom.Client.bulk_select(t.client, %{
               cancel
               | "selection" => %{"search" => tag, "status" => "waiting_for_approval"}
             })

    assert cancelled["counts"]["accepted"] == 4
    for run <- retry ++ waiting, do: await_status(run["workflow_id"], :cancelled)

    for bad <- [
          %{cancel | "selection" => %{}},
          %{cancel | "operation" => "delete"},
          Map.put(cancel, "value", 1),
          %{cancel | "selection" => %{"colour" => "red"}}
        ],
        do: assert({:error, %{status: 422}} = Loom.Client.bulk_select(t.client, bad))
  end

  test "a submission's idempotency window is accepted and reported over HTTP", t do
    name = "windowed-#{System.unique_integer([:positive])}"
    body = Map.put(submission(name), "idempotency_window_ms", 60_000)
    assert {:ok, %{"workflow_id" => id}} = Loom.Client.submit(t.client, body)
    assert {:ok, %{"workflow_id" => ^id}} = Loom.Client.submit(t.client, body)
    {:ok, run} = Loom.Client.get(t.client, id)
    assert run["idempotency_expires_at_unix_ms"] == run["created_at_unix_ms"] + 60_000

    # Without the window the same command ID is another, permanent identity.
    assert {:ok, %{"workflow_id" => other}} = Loom.Client.submit(t.client, submission(name))
    assert other != id

    for bad <- [999, 31_536_000_001, "60000"],
        do:
          assert(
            {:error, %{status: 422}} =
              Loom.Client.submit(t.client, %{body | "idempotency_window_ms" => bad})
          )
  end

  test "a delayed submission is held until its start over HTTP", t do
    name = "delayed-#{System.unique_integer([:positive])}"
    body = %{submission(name) | "workflow" => "simple"} |> Map.put("delay_ms", 600_000)
    assert {:ok, %{"workflow_id" => id}} = Loom.Client.submit(t.client, body)
    assert {:ok, %{"workflow_id" => ^id}} = Loom.Client.submit(t.client, body)
    {:ok, run} = Loom.Client.get(t.client, id)
    assert run["status"] == "held"
    assert run["start_at_unix_ms"] == run["created_at_unix_ms"] + 600_000

    for bad <- [
          Map.put(body, "start_at_unix_ms", 1),
          %{body | "delay_ms" => 0},
          %{body | "delay_ms" => "soon"}
        ],
        do:
          assert(
            {:error, %{status: 422}} =
              Loom.Client.submit(t.client, %{bad | "command_id" => name <> "-bad"})
          )

    {:ok, _} =
      Loom.Client.cancel(t.client, id, %{
        "command_id" => "stop",
        "expected_revision" => run["revision"],
        "reason" => "not needed"
      })

    assert {:ok, %{"status" => "cancelled"}} = Loom.Client.get(t.client, id)
  end

  test "a rewind corrects a step's input over HTTP", t do
    name = "corrected-#{System.unique_integer([:positive])}"

    {:ok, %{"workflow_id" => id}} =
      Loom.Client.submit(t.client, %{submission(name) | "workflow" => "simple"})

    await_status(id, :completed)
    input = %{"note" => "fixed"}

    command = %{
      "command_id" => name <> "-rw",
      "step_id" => "draft",
      "step_inputs" => [%{"step_id" => "draft", "input" => input}]
    }

    assert {:ok, %{"workflow_id" => new, "rerun_steps" => ["draft"]}} =
             Loom.Client.rewind(t.client, id, command)

    run = await_status(new, :completed)
    assert run["rewound_from"]["corrected_inputs"] == ["draft"]

    for bad <- [
          %{command | "step_inputs" => [%{"step_id" => "draft"}]},
          %{command | "step_inputs" => [%{"step_id" => "draft", "input" => 1, "x" => 2}]},
          %{command | "step_inputs" => %{"draft" => input}},
          %{command | "step_inputs" => [%{"step_id" => "nope", "input" => input}]}
        ],
        do:
          assert(
            {:error, %{status: 422}} =
              Loom.Client.rewind(t.client, id, %{bad | "command_id" => name <> "-bad"})
          )
  end

  test "timezone schedules cross the independent HTTP client unchanged", t do
    first = DateTime.to_unix(~U[2099-10-25 00:30:00Z], :millisecond)

    command =
      schedule_command("local")
      |> Map.delete("interval_ms")
      |> Map.merge(%{
        "cron" => "30 2 * * *",
        "timezone" => "Europe/Paris",
        "start_at_unix_ms" => first
      })

    assert {:ok, receipt} = Loom.Client.create_schedule(t.client, command)
    assert {:ok, ^receipt} = Loom.Client.create_schedule(t.client, command)
    assert {:ok, current} = Loom.Client.schedule(t.client, "local")
    assert current["timezone"] == "Europe/Paris"
    assert current["next_due_unix_ms"] == first
    assert current["timezone_database"] == :loom_timezone.version()
    assert current["dst_gap"] == "skip"
    assert current["dst_fold"] == "both"

    assert {:error, %{status: 422}} =
             Loom.Client.create_schedule(
               t.client,
               %{
                 command
                 | "timezone" => "Made/Up",
                   "schedule_id" => "invalid",
                   "command_id" => "invalid"
               }
             )
  end

  test "one-off schedules cross the HTTP client and reject mixed cadences", t do
    at = DateTime.to_unix(~U[2099-01-01 09:00:00Z], :millisecond)

    command =
      schedule_command("launch")
      |> Map.delete("interval_ms")
      |> Map.merge(%{"once" => true, "start_at_unix_ms" => at})

    assert {:ok, _} = Loom.Client.create_schedule(t.client, command)
    assert {:ok, current} = Loom.Client.schedule(t.client, "launch")
    assert current["once"] == true and current["next_due_unix_ms"] == at
    assert current["interval_ms"] == nil and current["cron"] == nil

    for {bad, id} <- [
          {Map.put(command, "interval_ms", 60_000), "mixed"},
          {%{command | "timezone" => "Europe/Paris"}, "zoned"}
        ] do
      assert {:error, %{status: 422}} =
               Loom.Client.create_schedule(t.client, %{
                 bad
                 | "schedule_id" => id,
                   "command_id" => id
               })
    end
  end

  test "registered schedules support exact triggers, receipts, history and revision checks", t do
    command = schedule_command("daily")
    assert {:ok, receipt} = Loom.Client.create_schedule(t.client, command)
    assert {:ok, ^receipt} = Loom.Client.create_schedule(t.client, command)

    assert {:error, %{status: 409}} =
             Loom.Client.create_schedule(t.client, %{command | "input" => %{}})

    assert {:error, %{status: 403}} =
             Loom.Client.create_schedule(t.client, %{command | "version" => "unknown"})

    assert {:ok, current} = Loom.Client.schedule(t.client, "daily")
    refute current["enabled"]
    assert {:ok, %{"schedules" => [^current]}} = Loom.Client.schedules(t.client)
    assert {:ok, %{"schedules" => []}} = Loom.Client.schedules(%{t.client | token: "b"})
    assert {:error, %{status: 404}} = Loom.Client.schedule(%{t.client | token: "b"}, "daily")

    trigger = %{
      "command_id" => "manual",
      "expected_revision" => current["revision"],
      "reason" => "reviewed"
    }

    assert {:ok, fired} = Loom.Client.trigger_schedule(t.client, "daily", trigger)
    assert {:ok, ^fired} = Loom.Client.trigger_schedule(t.client, "daily", trigger)
    assert {:ok, ^fired} = Loom.Client.schedule_result(t.client, "manual")

    assert {:error, %{status: 404}} =
             Loom.Client.schedule_result(%{t.client | token: "reader"}, "manual")

    assert {:ok, %{"occurrences" => [%{"workflow_id" => id, "status" => "accepted"}]}} =
             Loom.Client.schedule_history(t.client, "daily")

    await_status(id, :completed)

    change = %{
      "command_id" => "enable",
      "expected_revision" => current["revision"],
      "enabled" => true,
      "reason" => "reviewed"
    }

    assert {:ok, enabled} = Loom.Client.set_schedule(t.client, "daily", change)
    assert {:ok, ^enabled} = Loom.Client.set_schedule(t.client, "daily", change)

    assert {:error, %{status: 409}} =
             Loom.Client.set_schedule(t.client, "daily", %{change | "command_id" => "stale"})

    cron = schedule_command("cron") |> Map.delete("interval_ms") |> Map.put("cron", "0 12 * * *")
    assert {:ok, _} = Loom.Client.create_schedule(t.client, cron)
    assert {:ok, %{"has_more" => true}} = Loom.Client.schedules(t.client, limit: 1)
    :ets.insert(t.table, {{"a", :trigger_schedule}, true})
    assert {:error, %{status: 403}} = Loom.Client.trigger_schedule(t.client, "daily", trigger)
    :ets.insert(t.table, {{"a", :manage_schedules}, true})
    assert {:error, %{status: 403}} = Loom.Client.set_schedule(t.client, "daily", change)
  end

  test "bulk results retain mixed outcomes and replay rechecks batch authority", t do
    first = submit_run(t, "mixed-one")
    second = submit_run(t, "mixed-two")

    command = %{
      "command_id" => "mixed",
      "reason" => "reviewed",
      "targets" => [
        %{"workflow_id" => first["workflow_id"], "expected_revision" => first["revision"]},
        %{"workflow_id" => second["workflow_id"], "expected_revision" => 0}
      ]
    }

    assert {:ok, receipt} = Loom.Client.bulk_cancel(t.client, command)
    assert receipt["counts"]["accepted"] == 1
    assert receipt["counts"]["rejected"] == 1
    assert Enum.any?(receipt["results"], &(&1["code"] == "stale_revision"))
    assert {:ok, ^receipt} = Loom.Client.bulk_cancel(t.client, command)
    :ets.insert(t.table, {{"a", :bulk_cancel}, true})
    assert {:error, %{status: 403}} = Loom.Client.bulk_cancel(t.client, command)
    assert {:ok, ^receipt} = Loom.Client.bulk_result(t.client, "mixed")
    :ets.insert(t.table, {{"a", :read_bulk}, true})
    assert {:error, %{status: 403}} = Loom.Client.bulk_result(t.client, "mixed")
  end

  test "recurring dispatch checks current authority after template creation", t do
    create = %{
      schedule_command("revoked")
      | "start_at_unix_ms" => System.system_time(:millisecond) - 10_000
    }

    assert {:ok, _} = Loom.Client.create_schedule(t.client, create)
    {:ok, current} = Loom.Client.schedule(t.client, "revoked")
    :ets.insert(t.table, {{"a", :run_schedule}, true})

    enable = %{
      "command_id" => "enable-revoked",
      "expected_revision" => current["revision"],
      "enabled" => true,
      "reason" => "test"
    }

    assert {:ok, _} = Loom.Client.set_schedule(t.client, "revoked", enable)
    occurrence = await_occurrence(t, "revoked", 300)
    assert occurrence["status"] == "blocked"
    assert occurrence["reason"] == "forbidden"
    assert occurrence["workflow_id"] == nil
    assert {:ok, %{"workflows" => []}} = Loom.Client.list(t.client)
  end

  test "commands reject caller-selected scope, unknown fields and invalid bounds", t do
    for command <- [%{}, %{"command_id" => "x", "expected_revision" => 1, "scope" => "other"}] do
      assert {:error, %{status: 422}} = Loom.Client.resume(t.client, "missing", command)
    end

    target = %{"workflow_id" => "missing", "expected_revision" => 1}

    for targets <- [[], List.duplicate(target, 21), [Map.put(target, "scope", "other")]] do
      assert {:error, %{status: 422}} =
               Loom.Client.bulk_cancel(t.client, %{
                 "command_id" => "x",
                 "reason" => "test",
                 "targets" => targets
               })
    end

    for extra <- [
          %{"cron" => "0 12 * * *"},
          %{"misfire" => "invalid"},
          %{"timezone" => "Europe/Paris"},
          %{"definition" => %{}}
        ] do
      assert {:error, %{status: 422}} =
               Loom.Client.create_schedule(t.client, Map.merge(schedule_command("bad"), extra))
    end

    assert {:error, %{status: 422}} = Loom.Client.aggregate(t.client)
    assert {:error, %{status: 422}} = Loom.Client.history(t.client)

    conn =
      Plug.Test.conn(:post, "/v1/runs?scope=other", Jason.encode!(submission("bad")))
      |> Plug.Conn.put_req_header("authorization", "Bearer a")
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Loom.Server.Router.call(Loom.Server.Router.init(t.config))

    assert conn.status == 422
  end

  @tag :postgres
  test "schedule and bulk receipts survive a PostgreSQL instance restart", t do
    create = schedule_command("durable")
    {:ok, _} = Loom.Client.create_schedule(t.client, create)
    {:ok, current} = Loom.Client.schedule(t.client, "durable")

    trigger = %{
      "command_id" => "durable-trigger",
      "expected_revision" => current["revision"],
      "reason" => "test"
    }

    {:ok, fired} = Loom.Client.trigger_schedule(t.client, "durable", trigger)

    {:ok, %{"occurrences" => [%{"workflow_id" => id}]}} =
      Loom.Client.schedule_history(t.client, "durable")

    await_status(id, :completed)
    run = submit_run(t, "bulk-durable")

    command = %{
      "command_id" => "durable-bulk",
      "reason" => "test",
      "targets" => [
        %{"workflow_id" => run["workflow_id"], "expected_revision" => run["revision"]}
      ]
    }

    {:ok, cancelled} = Loom.Client.bulk_cancel(t.client, command)
    await_status(run["workflow_id"], :cancelled)
    stop_supervised!({Loom.Instance, t.options[:id]})
    start_supervised!({Loom, t.options})
    assert {:ok, ^fired} = Loom.Client.trigger_schedule(t.client, "durable", trigger)
    assert {:ok, ^fired} = Loom.Client.schedule_result(t.client, "durable-trigger")

    assert {:ok, %{"occurrences" => [%{"workflow_id" => ^id}]}} =
             Loom.Client.schedule_history(t.client, "durable")

    assert {:ok, ^cancelled} = Loom.Client.bulk_result(t.client, "durable-bulk")
    assert {:ok, ^cancelled} = Loom.Client.bulk_cancel(t.client, command)
  end

  defp submission(id),
    do: %{
      "command_id" => id,
      "workflow" => "draft-review",
      "version" => "1",
      "host_run_id" => id,
      "input" => %{}
    }

  defp context(token),
    do: %{
      schema_version: 1,
      scope: %{
        application: if(token == "reader", do: "a", else: token),
        tenant: "t",
        resource: "r"
      },
      actor: %{id: token, authority_ref: token}
    }

  defp submit_run(t, name, mode \\ nil) do
    command = %{submission(name) | "input" => if(mode, do: %{"mode" => mode}, else: %{})}
    {:ok, %{"workflow_id" => id}} = Loom.Client.submit(t.client, command)
    await_status(id, if(mode, do: :suspended, else: :waiting_for_approval))
  end

  defp await_status(id, status) do
    {:ok, run} = Loom.Testing.await_status(__MODULE__.Instance, context("a"), id, status)
    wire(run)
  end

  defp attempt_command(run, id),
    do: %{
      "command_id" => id,
      "expected_revision" => run["revision"],
      "step_id" => "draft",
      "attempt_id" => hd(hd(run["steps"])["attempts"])["attempt_id"]
    }

  defp retry_ready(t, name) do
    run = submit_run(t, name, "retry")

    {:ok, _} =
      Loom.Client.reconcile(
        t.client,
        run["workflow_id"],
        attempt_command(run, name <> "-inspect")
      )

    await_run(t, run["workflow_id"], & &1["continuation"]["retry"]["eligible"])
  end

  defp await_run(t, id, predicate, remaining \\ 300)
  defp await_run(_, _, _, 0), do: flunk("Run did not reach expected recovery state")

  defp await_run(t, id, predicate, remaining) do
    {:ok, run} = Loom.Client.get(t.client, id)

    if predicate.(run),
      do: run,
      else:
        (
          Process.sleep(10)
          await_run(t, id, predicate, remaining - 1)
        )
  end

  defp await_occurrence(_, _, 0), do: flunk("No final schedule occurrence")

  defp await_occurrence(t, id, remaining) do
    case Loom.Client.schedule_history(t.client, id) do
      {:ok, %{"occurrences" => [%{"status" => status} = entry]}} when status != "pending" ->
        entry

      _ ->
        Process.sleep(10)
        await_occurrence(t, id, remaining - 1)
    end
  end

  test "a schedule backfills past slots over HTTP and its runs report their slot", t do
    day = 86_400_000
    start = div(System.system_time(:millisecond), day) * day - 3 * day

    assert {:ok, _} =
             Loom.Client.create_schedule(t.client, %{
               schedule_command("past")
               | "start_at_unix_ms" => start
             })

    {:ok, current} = Loom.Client.schedule(t.client, "past")

    backfill = %{
      "command_id" => "rebuild",
      "expected_revision" => current["revision"],
      "start_at_unix_ms" => start,
      "end_before_unix_ms" => start + 2 * day,
      "reason" => "Rebuild two days"
    }

    assert {:ok, %{"slots" => 2, "first_slot_unix_ms" => ^start}} =
             Loom.Client.backfill_schedule(t.client, "past", backfill)

    occurrences =
      Enum.find_value(1..100, fn _ ->
        case Loom.Client.schedule_history(t.client, "past") do
          {:ok, %{"occurrences" => [_, _] = o}} ->
            if Enum.all?(o, &(&1["status"] == "accepted")), do: o

          _ ->
            Process.sleep(50) && nil
        end
      end)

    assert Enum.map(occurrences, & &1["kind"]) == ["backfill", "backfill"]

    for %{"workflow_id" => id, "scheduled_for_unix_ms" => at} <- occurrences do
      assert {:ok, %{"schedule" => %{"kind" => "backfill", "scheduled_for_unix_ms" => ^at}}} =
               Loom.Client.get(t.client, id)
    end

    assert {:error, %{status: 422, response: %{"error" => %{"code" => "backfill_in_future"}}}} =
             Loom.Client.backfill_schedule(t.client, "past", %{
               backfill
               | "command_id" => "future",
                 "expected_revision" => current["revision"] + 1,
                 "end_before_unix_ms" => System.system_time(:millisecond) + day
             })
  end

  defp schedule_command(id),
    do: %{
      "command_id" => "create-" <> id,
      "schedule_id" => id,
      "workflow" => "simple",
      "version" => "1",
      "input" => %{"nullable" => nil},
      "interval_ms" => 86_400_000,
      "start_at_unix_ms" => System.system_time(:millisecond) + 120_000,
      "timezone" => "UTC",
      "misfire" => "coalesce",
      "misfire_grace_ms" => 1000,
      "enabled" => false,
      "reason" => "reviewed"
    }

  defp wire(:null), do: nil

  defp wire(value) when is_map(value),
    do: Map.new(value, fn {k, v} -> {to_string(k), wire(v)} end)

  defp wire(value) when is_list(value), do: Enum.map(value, &wire/1)

  defp wire(value) when is_atom(value) and value not in [true, false, nil],
    do: Atom.to_string(value)

  defp wire(value), do: value
end
