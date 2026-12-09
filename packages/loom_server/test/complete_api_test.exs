# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.CompleteAPITest do
  use ExUnit.Case, async: false
  alias Loom.Client.Commands, as: C

  defmodule Policy do
    def authorize(action, context, _, %{table: table}) do
      if :ets.member(table, {context.actor.id, action}), do: :deny, else: :allow
    end
  end

  defmodule Redactor do
    def redact(record, _),
      do: {:ok, %{record | text: String.replace(record.text, "secret", "[redacted]")}}
  end

  defmodule Operation do
    def execute(e, %{owner: owner} = opts) do
      count = e.input["workflow"]["logs"] || 1

      for _ <- 1..count,
          do:
            Loom.Activity.emit(opts, %{
              schema_version: 1,
              kind: :log,
              level: :info,
              text: "secret"
            })

      if e.input["workflow"]["hold"] do
        send(owner, {:held, e.workflow_id, e.attempt_id, self()})
        receive do: (:finish -> :ok)
      end

      send(owner, {:executed, e.workflow_id})

      Loom.Operation.result(e, :completed, %{},
        usage_microunits: 10,
        receipt_ref: "verified-fixture"
      )
    end
  end

  setup tags do
    table = :ets.new(:complete_api, [:public])

    opts = [
      id: "complete-api-#{System.unique_integer([:positive])}",
      name: __MODULE__.Instance,
      storage: Loom.ServerTestStorage.storage(),
      telemetry: true,
      budget_microunits: 100_000,
      event_history_limit: Map.get(tags, :event_history_limit, 10_000),
      authorization: %{module: Policy, options: %{table: table}},
      activity: %{module: Redactor, options: %{}},
      operations: %{
        {"fixture.draft", "1"} => %{
          module: Operation,
          options: %{owner: self()},
          effect: :read_only,
          reserve_microunits: 10
        }
      }
    ]

    start_supervised!({Loom, opts})
    definition = Loom.Testing.fixture()
    definition = %{definition | steps: [hd(definition.steps)]}
    definition = put_in(definition, [:limits, :max_cost_microunits], 100)

    roles = %{
      "app" => [:application],
      "other" => [:application],
      "op" => [:operator],
      "billing" => [:accounting],
      "reporter" => [:reporter],
      "all" => [:operator, :accounting, :reporter],
      "op2" => [:operator]
    }

    server =
      start_supervised!(
        {Loom.Server,
         instance: __MODULE__.Instance,
         workflows: %{{"draft-review", "1"} => definition},
         http: [port: 0],
         authenticate: fn token ->
           if Map.has_key?(roles, token) and not :ets.member(table, {:revoked, token}),
             do:
               {:ok,
                %{
                  context: context(token),
                  workflows: [{"draft-review", "1"}],
                  roles: roles[token]
                }},
             else: :error
         end}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{client: %{url: "http://127.0.0.1:#{port}", token: "app"}, table: table, options: opts}
  end

  test "capabilities describe every method and sensitive roles cannot be inherited", t do
    {:ok, app} = Loom.Client.capabilities(t.client)
    refute "capacity" in app["methods"]
    refute "budget" in app["methods"]
    refute "report_attempt" in app["methods"]
    assert "subscribe" in app["methods"]
    assert {:ok, all} = Loom.Client.capabilities(as(t, "all"))

    methods =
      Loom.__info__(:functions)
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()
      |> Enum.reject(&(&1 in [:start_link, :child_spec]))
      |> Enum.map(&to_string/1)
      # Read tokens are minted by the server for browsers, not by the Loom API.
      |> Kernel.++(["create_read_token"])
      |> Enum.sort()

    assert all["methods"] == methods

    for method <- [:capacity, :outstanding_capacity, :budget, :telemetry] do
      assert {:error, %{status: 403}} = apply(Loom.Client, method, [t.client])
    end

    assert {:error, %{status: 403}} = Loom.Client.budget(as(t, "op"))
    assert {:error, %{status: 403}} = Loom.Client.capacity(as(t, "billing"))

    assert {:error, %{status: 403}} =
             Loom.Client.set_capacity(t.client, %{"roles" => ["operator"]})
  end

  test "capacity pause, receipt isolation and current policy survive replay", t do
    client = as(t, "op")
    {:ok, original} = Loom.Client.capacity(client)
    pause = C.capacity(original, "pause", 0, "reviewed")
    assert {:ok, receipt} = Loom.Client.set_capacity(client, pause)
    {:ok, %{"workflow_id" => id}} = Loom.Client.submit(t.client, submission("queued"))
    refute_receive {:executed, ^id}, 50
    {:ok, paused} = Loom.Client.capacity(client)
    resume = C.capacity(paused, "resume", 2, "reviewed")
    assert {:ok, _} = Loom.Client.set_capacity(client, resume)
    await(id)
    assert {:ok, ^receipt} = Loom.Client.set_capacity(client, pause)
    assert {:ok, ^receipt} = Loom.Client.capacity_result(client, "pause")
    assert {:ok, %{"max_workers" => 2}} = Loom.Client.capacity(client)
    assert {:error, %{status: 404}} = Loom.Client.capacity_result(as(t, "op2"), "pause")

    assert {:error, %{status: 409}} =
             Loom.Client.set_capacity(client, %{pause | "command_id" => "stale"})

    assert {:error, %{status: 409}} =
             Loom.Client.set_capacity(client, %{pause | "max_workers" => 3})

    :ets.insert(t.table, {{"op", :manage_capacity}, true})
    assert {:error, %{status: 403}} = Loom.Client.set_capacity(client, pause)
    assert {:ok, ^receipt} = Loom.Client.capacity_result(client, "pause")
    :ets.insert(t.table, {{"op", :observe_capacity}, true})
    assert {:error, %{status: 403}} = Loom.Client.capacity(client)
  end

  test "nullable budget and outstanding settings retain their independent receipts", t do
    for {read, write, result, builder, key, token} <- [
          {:budget, :set_budget, :budget_result, :budget, "budget_microunits", "billing"},
          {:outstanding_capacity, :set_outstanding_capacity, :outstanding_capacity_result,
           :outstanding_capacity, "max_outstanding", "op"}
        ] do
      client = as(t, token)
      {:ok, initial} = apply(Loom.Client, read, [client])
      command = apply(C, builder, [initial, "disable", nil, "reviewed"])
      assert {:ok, receipt} = apply(Loom.Client, write, [client, command])
      assert {:ok, snapshot} = apply(Loom.Client, read, [client])
      assert snapshot[key] == nil

      assert {:ok, _} =
               apply(Loom.Client, write, [
                 client,
                 apply(C, builder, [snapshot, "raise", 1000, "reviewed"])
               ])

      assert {:ok, ^receipt} = apply(Loom.Client, write, [client, command])
      assert {:ok, ^receipt} = apply(Loom.Client, result, [client, "disable"])
      assert {:ok, current} = apply(Loom.Client, read, [client])
      assert current[key] == 1000

      assert {:error, %{status: 422}} =
               apply(Loom.Client, write, [client, Map.put(command, key, -1)])

      :ets.insert(
        t.table,
        {{token, if(read == :budget, do: :observe_budget, else: :observe_capacity)}, true}
      )

      assert {:error, %{status: 403}} = apply(Loom.Client, result, [client, "disable"])
    end
  end

  test "attempt reports stay separate from verified accounting and preserve unknown measurements",
       t do
    {id, run, attempt} = run(t, "reports")
    {:ok, evidence} = Loom.Client.attempt(t.client, id, "draft", attempt)

    changes = %{
      "measurements" => %{
        "status" => "reported",
        "counters" => [%{"name" => "input_tokens", "unit" => "tokens", "value" => 7}]
      },
      "attribution" => %{
        "status" => "reported",
        "identities" => [%{"kind" => "model", "name" => "fixture", "source" => "test"}]
      }
    }

    command = C.report_attempt(evidence, "late", "final report", changes)

    assert {:error, %{status: 403}} =
             Loom.Client.report_attempt(t.client, id, "draft", attempt, command)

    reporter = as(t, "reporter")

    assert {:ok, %{"duplicate" => false, "revision" => 1}} =
             Loom.Client.report_attempt(reporter, id, "draft", attempt, command)

    assert {:ok, %{"duplicate" => true, "revision" => 1}} =
             Loom.Client.report_attempt(reporter, id, "draft", attempt, command)

    assert {:error, %{status: 409}} =
             Loom.Client.report_attempt(reporter, id, "draft", attempt, %{
               command
               | "reason" => "changed"
             })

    metrics = [%{name: "input_tokens", unit: "tokens"}, %{name: "output_tokens", unit: "tokens"}]

    assert {:ok, page} =
             Loom.Client.measurements(t.client, id, metrics,
               include_contributors: true,
               contributor_limit: 1
             )

    assert [%{"total_value" => 7}, %{"total_value" => nil}] = page["metrics"]
    assert [%{"attempt_id" => ^attempt}] = page["contributors"]["entries"]
    {:ok, evidence} = Loom.Client.attempt(t.client, id, "draft", attempt)
    assert evidence["budget"]["usage_microunits"] == 10

    {:ok, correction} =
      C.correct_usage(run, evidence, "refund", 5, "private-correction", "reviewed")

    assert {:error, %{status: 403}} =
             Loom.Client.correct_usage(reporter, id, "draft", attempt, correction)

    assert {:ok, receipt} =
             Loom.Client.correct_usage(as(t, "billing"), id, "draft", attempt, correction)

    assert {:ok, ^receipt} =
             Loom.Client.correct_usage(as(t, "billing"), id, "draft", attempt, correction)

    assert {:ok, evidence} = Loom.Client.attempt(t.client, id, "draft", attempt)
    assert evidence["budget"]["usage_microunits"] == 5
    refute Jason.encode!(evidence) =~ "private-correction"
    assert {:error, %{status: 404}} = Loom.Client.measurements(as(t, "other"), id, metrics)

    assert {:error, %{status: 422}} =
             Loom.Client.measurements(t.client, id, [
               %{name: "tokens", unit: "tokens", scope: "other"}
             ])

    assert {:error, %{status: 422}} =
             Loom.Client.report_attempt(
               reporter,
               id,
               "draft",
               attempt,
               put_in(command, ["measurements", "scope"], "other")
             )

    :ets.insert(t.table, {{"reporter", :report_attempt}, true})

    assert {:error, %{status: 403}} =
             Loom.Client.report_attempt(reporter, id, "draft", attempt, command)

    :ets.insert(t.table, {{"billing", :correct_usage}, true})

    assert {:error, %{status: 403}} =
             Loom.Client.correct_usage(as(t, "billing"), id, "draft", attempt, correction)
  end

  test "service observations keep native availability and instance telemetry permission", t do
    assert {:ok, resources} = Loom.Client.resources(t.client)
    assert resources["status"] == "not_configured"
    assert {:ok, executors} = Loom.Client.executors(t.client)
    assert executors["status"] == "not_configured"
    run(t, "telemetry")
    assert {:ok, telemetry} = Loom.Client.telemetry(as(t, "op"))
    assert Enum.any?(telemetry["series"], &(&1["operation"] == "submit" and &1["ok_count"] > 0))

    for {method, action, token} <- [
          {:resources, :observe_resources, "app"},
          {:executors, :observe_executors, "app"},
          {:telemetry, :observe_telemetry, "op"}
        ] do
      :ets.insert(t.table, {{token, action}, true})
      assert {:error, %{status: 403}} = apply(Loom.Client, method, [as(t, token)])
    end
  end

  test "child submission binds an active parent attempt and exact replay retains lineage", t do
    {:ok, %{"workflow_id" => parent}} =
      Loom.Client.submit(t.client, submission("parent", %{"hold" => true}))

    assert_receive {:held, ^parent, attempt, worker}, 5000
    command = submission("child")

    assert {:error, %{status: 404}} =
             Loom.Client.submit_child(as(t, "other"), parent, "draft", attempt, command)

    assert {:error, %{status: 422}} =
             Loom.Client.submit_child(t.client, parent, "wrong", attempt, command)

    assert {:ok, %{"workflow_id" => child} = receipt} =
             Loom.Client.submit_child(t.client, parent, "draft", attempt, command)

    await(child)

    assert {:ok, %{"child_runs" => [%{"workflow_id" => ^child}]}} =
             Loom.Client.child_runs(t.client, parent, "draft", attempt)

    send(worker, :finish)
    await(parent)
    assert {:ok, ^receipt} = Loom.Client.submit_child(t.client, parent, "draft", attempt, command)

    assert {:error, %{status: 422}} =
             Loom.Client.submit_child(
               t.client,
               parent,
               "draft",
               attempt,
               submission("late-child")
             )

    assert {:error, %{status: 422}} =
             Loom.Client.submit_child(
               t.client,
               parent,
               "draft",
               attempt,
               Map.put(command, "parent_run", %{})
             )
  end

  test "SSE event subscriptions apply backpressure, owner-only acknowledgements and current authority",
       t do
    {id, _, _} = run(t, "events")
    assert {:ok, sub} = Loom.Client.subscribe(t.client, id, limit: 1, interval: 10)
    assert_receive {:loom_events, ^sub, [event], cursor}, 5000
    assert event["sequence"] == cursor
    refute_receive {:loom_events, ^sub, _, _}, 50

    assert Task.async(fn -> Loom.Client.Subscription.ack(sub, cursor) end) |> Task.await() ==
             {:error, :invalid_ack}

    assert {:error, :invalid_ack} = Loom.Client.Subscription.ack(sub, cursor + 1)
    assert :ok = Loom.Client.Subscription.ack(sub, cursor)
    assert_receive {:loom_events, ^sub, [_], next}, 5000
    assert next > cursor
    :ets.insert(t.table, {{:revoked, "app"}, true})
    :ok = Loom.Client.Subscription.ack(sub, next)
    assert_receive {:loom_subscription_error, ^sub, %{status: 401}}, 5000
    assert {:ok, other} = Loom.Client.subscribe(as(t, "other"), id)
    assert_receive {:loom_subscription_error, ^other, %{status: 404}}, 5000
  end

  test "activity SSE delivers redacted pages and stops on retained gaps", t do
    {id, _, attempt} = run(t, "activity")

    assert {:ok, sub} =
             Loom.Client.subscribe_activity(t.client, id, "draft", attempt, interval: 10)

    assert_receive {:loom_activity, ^sub, page}, 5000
    assert [%{"text" => "[redacted]"}] = page["entries"]
    assert :ok = Loom.Client.Subscription.ack(sub, page["next_cursor"])
    :ok = Loom.Client.Subscription.stop(sub)
    {gap_id, _, gap_attempt} = run(t, "gap", %{"logs" => 70})
    assert {:ok, gap} = Loom.Client.subscribe_activity(t.client, gap_id, "draft", gap_attempt)
    assert_receive {:loom_subscription_error, ^gap, %{reason: :cursor_recovery_required}}, 5000

    assert {:error, %{reason: :invalid_subscription_options}} =
             Loom.Client.subscribe(t.client, id, limit: 101)
  end

  @tag event_history_limit: 2
  test "expired event subscriptions stop without silently advancing", t do
    {id, _, _} = run(t, "expired")
    {:ok, sub} = Loom.Client.subscribe(t.client, id)

    assert_receive {:loom_subscription_error, ^sub,
                    %{
                      status: 409,
                      response: %{
                        "error" => %{"code" => "cursor_expired", "oldest_cursor" => oldest}
                      }
                    }},
                   5000

    assert oldest > 0
    {:ok, resumed} = Loom.Client.subscribe(t.client, id, after_sequence: oldest)
    assert_receive {:loom_events, ^resumed, events, _}, 5000
    assert length(events) == 2
    Loom.Client.Subscription.stop(resumed)
  end

  @tag :postgres
  test "administration and evidence survive PostgreSQL instance restart without reapplying settings",
       t do
    {id, run, attempt} = run(t, "durable-report")
    client = as(t, "all")
    {:ok, evidence} = Loom.Client.attempt(client, id, "draft", attempt)

    command =
      C.report_attempt(evidence, "report", "durable", %{
        "measurements" => %{
          "status" => "reported",
          "counters" => [%{"name" => "input_tokens", "unit" => "tokens", "value" => 0}]
        }
      })

    {:ok, _} = Loom.Client.report_attempt(client, id, "draft", attempt, command)
    {:ok, correction} = C.correct_usage(run, evidence, "correction", 4, "verified", "reviewed")
    {:ok, corrected} = Loom.Client.correct_usage(client, id, "draft", attempt, correction)

    receipts =
      for {read, write, result, builder} <- [
            {:capacity, :set_capacity, :capacity_result, :capacity},
            {:budget, :set_budget, :budget_result, :budget},
            {:outstanding_capacity, :set_outstanding_capacity, :outstanding_capacity_result,
             :outstanding_capacity}
          ] do
        {:ok, current} = apply(Loom.Client, read, [client])
        change = apply(C, builder, [current, to_string(read), 2, "reviewed"])
        {:ok, receipt} = apply(Loom.Client, write, [client, change])
        {write, result, change, receipt}
      end

    stop_supervised!({Loom.Instance, t.options[:id]})
    start_supervised!({Loom, t.options})

    for {write, result, change, receipt} <- receipts do
      assert {:ok, ^receipt} = apply(Loom.Client, result, [client, change["command_id"]])
      assert {:ok, ^receipt} = apply(Loom.Client, write, [client, change])
    end

    assert {:ok, %{"duplicate" => true}} =
             Loom.Client.report_attempt(client, id, "draft", attempt, command)

    assert {:ok, ^corrected} = Loom.Client.correct_usage(client, id, "draft", attempt, correction)

    assert {:ok,
            %{"attempt_report" => %{"revision" => 1}, "budget" => %{"usage_microunits" => 4}}} =
             Loom.Client.attempt(client, id, "draft", attempt)
  end

  defp as(t, token), do: %{t.client | token: token}

  defp context(token),
    do: %{
      schema_version: 1,
      scope: %{
        application: if(token == "other", do: "other", else: "app"),
        tenant: "t",
        resource: "r"
      },
      actor: %{id: token, authority_ref: token}
    }

  defp submission(id, input \\ %{}), do: C.submit("draft-review", "1", id, id, input)

  defp run(t, name, input \\ %{}) do
    {:ok, %{"workflow_id" => id}} = Loom.Client.submit(t.client, submission(name, input))
    await(id)
    {:ok, run} = Loom.Client.get(t.client, id)
    {id, run, hd(hd(run["steps"])["attempts"])["attempt_id"]}
  end

  defp await(id) do
    assert {:ok, run} =
             Loom.Testing.await_status(__MODULE__.Instance, context("app"), id, :completed)

    run
  end
end
