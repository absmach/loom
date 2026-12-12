# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.RemoteJournalTest do
  use ExUnit.Case, async: false
  alias Loom.Client.Worker, as: W

  # Denies the run owner's `execute` once the test revokes it.
  defmodule Policy do
    def authorize(:execute, %{actor: %{id: "app"}}, _, _) do
      if :persistent_term.get({__MODULE__, :revoked}, false), do: :deny, else: :allow
    end

    def authorize(_, _, _, _), do: :allow
  end

  defmodule NeverExecute do
    def execute(_, _), do: raise("remote dispatch invoked local executor")
  end

  setup do
    :persistent_term.put({Policy, :revoked}, false)

    entry = %{
      module: NeverExecute,
      options: %{},
      effect: :billable,
      dispatch: :remote,
      journaled: true
    }

    start_supervised!(
      {Loom,
       id: "remote-journal-#{System.unique_integer([:positive])}",
       name: __MODULE__.Instance,
       storage: Loom.ServerTestStorage.storage(),
       authorization: %{module: Policy, options: %{}},
       rate_limits: %{"tpm" => %{limit: 10, period_ms: 60_000}},
       circuit_breakers: %{"model" => %{failure_threshold: 1, open_ms: 30_000}},
       fault_injection: true,
       operations: %{{"fixture.draft", "1"} => entry}}
    )

    definition =
      Loom.Workflow.new("retrying",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 8,
          max_attempts: 3,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("draft", "fixture.draft", "1",
        spawn: %{max_children: 2, definitions: [%{name: "leaf", definition: leaf()}]}
      )

    server =
      start_supervised!(
        {Loom.Server,
         [
           instance: __MODULE__.Instance,
           workflows: %{{"retrying", "1"} => definition},
           http: [port: 0],
           authenticate: fn token ->
             {:ok,
              %{
                context: %{
                  schema_version: 1,
                  scope: %{tenant: "test", application: "app", resource: "runs"},
                  actor: %{id: token, authority_ref: token}
                },
                workflows: [{"retrying", "1"}],
                roles:
                  case token do
                    "app" -> [:application]
                    "ops" -> [:operator]
                    _ -> [:worker]
                  end
              }}
           end
         ]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    app = %{url: "http://127.0.0.1:#{port}", token: "app"}

    {:ok, %{"workflow_id" => id}} =
      Loom.Client.submit(app, %{
        "command_id" => "submit",
        "workflow" => "retrying",
        "version" => "1",
        "host_run_id" => "host",
        "input" => %{}
      })

    %{app: app, worker: %{app | token: "worker"}, id: id}
  end

  test "after the run owner loses access, no new journaled call may begin", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)

    call = fn key ->
      Map.merge(first, %{"key" => key, "effect" => "uncertain_mutation", "input" => %{}})
    end

    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, call.("charge"))

    :persistent_term.put({Policy, :revoked}, true)
    assert {:error, %{status: 403}} = W.journal_begin(c.worker, call.("email"))

    # A call that began before the revocation still records its result.
    commit =
      Map.merge(first, %{
        "key" => "charge",
        "outcome" => "completed",
        "result" => %{"id" => "ch_1"}
      })

    assert {:ok, %{"state" => "completed"}} = W.journal_commit(c.worker, commit)
  end

  test "a paused run stops a remote worker at its next call and resumes it on unpause", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)

    call = fn attempt, key ->
      Map.merge(attempt, %{"key" => key, "effect" => "read_only", "input" => %{}})
    end

    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, call.(first, "plan"))

    commit =
      Map.merge(first, %{"key" => "plan", "outcome" => "completed", "result" => %{"plan" => 1}})

    assert {:ok, _} = W.journal_commit(c.worker, commit)

    pause = %{"command_id" => "pause", "reason" => "inspect"}
    assert {:ok, %{"accepted" => true}} = Loom.Client.pause(c.app, c.id, pause)

    assert {:error, %{status: 409}} =
             Loom.Client.pause(c.app, c.id, %{pause | "command_id" => "again"})

    # The next call does not run: the worker ends the attempt as yielded.
    assert {:ok, %{"state" => "yield"}} = W.journal_begin(c.worker, call.(first, "search"))
    assert {:ok, _} = W.complete(c.worker, yielded(first, "search"))

    eventually(fn ->
      match?(
        {:ok, %{"status" => "paused", "pause" => %{"reason" => "inspect"}}},
        Loom.Client.get(c.app, c.id)
      )
    end)

    assert {:ok, %{"attempts" => []}} = W.pending(c.worker, %{"workflow_id" => c.id})

    assert {:ok, _} =
             Loom.Client.unpause(c.app, c.id, %{"command_id" => "go", "reason" => "fine"})

    # A new attempt reuses the recorded call, then makes the new one.
    second = claim(c, 2)
    assert {:ok, _} = W.start(c.worker, second)

    assert {:ok, %{"state" => "completed", "result" => %{"plan" => 1}}} =
             W.journal_begin(c.worker, call.(second, "plan"))

    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, call.(second, "search"))
  end

  test "a remote worker journals calls under its claim and reads them back", c do
    first = claim(c, 1)
    begin = Map.merge(first, %{"key" => "plan", "effect" => "billable", "input" => %{"q" => "x"}})

    assert {:error, %{status: 409, response: %{"error" => %{"code" => "lease_expired"}}}} =
             W.journal_begin(c.worker, begin)

    assert {:ok, _} = W.start(c.worker, first)

    assert {:ok, %{"state" => "new", "idempotency_key" => "loom_" <> _ = key}} =
             W.journal_begin(c.worker, begin)

    # A replayed begin carries the same idempotency key.
    assert {:ok, %{"state" => "new", "idempotency_key" => ^key}} =
             W.journal_begin(c.worker, begin)

    commit =
      Map.merge(first, %{
        "key" => "plan",
        "outcome" => "completed",
        "result" => %{"plan" => [1, 2]}
      })

    assert {:ok, %{"state" => "completed"}} = W.journal_commit(c.worker, commit)
    assert {:ok, %{"state" => "completed"}} = W.journal_commit(c.worker, commit)

    assert {:error, %{status: 422}} =
             W.journal_commit(c.worker, %{commit | "result" => %{"plan" => []}})

    assert {:ok, %{"state" => "completed", "result" => %{"plan" => [1, 2]}}} =
             W.journal_begin(c.worker, begin)

    assert {:error, %{status: 422, response: %{"error" => %{"code" => "journal_divergence"}}}} =
             W.journal_begin(c.worker, %{begin | "input" => %{"q" => "y"}})

    assert {:error, %{status: 422}} = W.journal_begin(c.worker, %{begin | "effect" => "magic"})

    assert {:ok,
            %{"entries" => [%{"key" => "plan", "status" => "completed", "effect" => "billable"}]}} =
             Loom.Client.journal(c.app, c.id, "draft")

    assert {:error, %{status: 403}} = Loom.Client.journal(c.worker, c.id, "draft")
  end

  test "a commit answers with the result as a later begin reads it back, byte for byte", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)
    call = Map.merge(first, %{"key" => "plan", "effect" => "read_only", "input" => %{}})
    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, call)

    # Raw JSON, so the order of keys sent is the code's: reversed, nested, and an
    # object larger than 32 keys (an Erlang map in hash order, not sorted).
    wide = Enum.map_join(40..1//-1, ",", &~s("k#{&1}":#{&1}))
    result = ~s({"z":{"y":1,"b":[{"d":1,"c":2}]},"wide":{#{wide}},"a":1.5})
    identity = Enum.map_join(first, ",", fn {k, v} -> ~s("#{k}":"#{v}") end)

    commit =
      post(
        c,
        "/v1/worker/journal_commit",
        ~s({#{identity},"key":"plan","outcome":"completed","result":#{result}})
      )

    begin =
      post(
        c,
        "/v1/worker/journal_begin",
        ~s({#{identity},"key":"plan","effect":"read_only","input":{}})
      )

    assert %{"state" => "completed", "result" => recorded} = commit
    assert %{"state" => "completed", "result" => ^recorded} = begin
    assert Jason.encode!(commit["result"]) == Jason.encode!(begin["result"])
    # It is the value sent, in Loom's order.
    assert Jason.decode!(Jason.encode!(recorded)) == Jason.decode!(result)
  end

  # A worker request with its raw JSON body; the reply's "result" keeps its key order.
  defp post(c, path, body) do
    {:ok, {{_, 200, _}, _, reply}} =
      :httpc.request(
        :post,
        {String.to_charlist(c.worker.url <> path),
         [{~c"authorization", ~c"Bearer " ++ String.to_charlist(c.worker.token)}],
         ~c"application/json", body},
        [],
        body_format: :binary
      )

    reply
    |> Jason.decode!(objects: :ordered_objects)
    |> then(&%{"state" => &1["state"], "result" => &1["result"]})
  end

  test "a remote worker yields on sleep and wait and resumes on later attempts", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)
    nap = Map.merge(first, %{"key" => "nap", "kind" => "sleep", "duration_ms" => 50})
    assert {:ok, %{"state" => "yield"}} = W.journal_begin(c.worker, nap)
    assert {:ok, _} = W.complete(c.worker, yielded(first, "nap"))

    second = claim(c, 2)
    assert {:ok, _} = W.start(c.worker, second)

    assert {:ok, %{"state" => "completed"}} =
             W.journal_begin(c.worker, %{
               nap
               | "attempt_id" => second["attempt_id"],
                 "claim_id" => second["claim_id"]
             })

    approval =
      Map.merge(second, %{
        "key" => "approval",
        "kind" => "wait",
        "signal_name" => "approved",
        "timeout_ms" => 30_000
      })

    assert {:ok, %{"state" => "yield"}} = W.journal_begin(c.worker, approval)
    assert {:ok, _} = W.complete(c.worker, yielded(second, "approval"))

    {:ok, run} =
      eventually(fn ->
        case Loom.Client.get(c.app, c.id) do
          {:ok,
           %{
             "steps" => [
               %{"status" => "waiting_signal", "yield" => %{"signal_name" => "approved"}}
             ]
           }} = ok ->
            ok

          _ ->
            false
        end
      end)

    assert {:ok, _} =
             Loom.Client.signal(c.app, c.id, %{
               "command_id" => "approve",
               "expected_revision" => run["revision"],
               "step_id" => "draft",
               "signal_name" => "approved",
               "value" => %{"ok" => true}
             })

    third = claim(c, 3)
    assert {:ok, _} = W.start(c.worker, third)
    resumed = %{approval | "attempt_id" => third["attempt_id"], "claim_id" => third["claim_id"]}

    assert {:ok,
            %{"state" => "completed", "result" => %{"ok" => true}, "wait_outcome" => "signalled"}} =
             W.journal_begin(c.worker, resumed)

    done = Map.merge(third, %{"outcome" => "completed", "output" => %{}, "receipt_ref" => "done"})
    assert {:ok, _} = W.complete(c.worker, done)

    eventually(fn ->
      match?({:ok, %{"status" => "completed"}}, Loom.Client.get(c.app, c.id))
    end)
  end

  defp yielded(command, key),
    do:
      Map.merge(command, %{
        "outcome" => "yielded",
        "output" => nil,
        "receipt_ref" => "loom:yield:" <> key
      })

  test "a remote worker reads and writes durable memory once; hosts use it over HTTP", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)
    entry = fn fields -> Map.merge(first, fields) end

    assert {:ok, %{"written" => true, "revision" => r}} =
             Loom.Client.put_memory(c.app, "profiles", "u/1", %{"visits" => 1},
               expected_revision: 0
             )

    assert {:error, %{status: 409, response: %{"error" => %{"code" => "stale_revision"}}}} =
             Loom.Client.put_memory(c.app, "profiles", "u/1", %{"visits" => 9},
               expected_revision: 0
             )

    get =
      entry.(%{
        "key" => "read",
        "kind" => "memory_get",
        "store" => "profiles",
        "memory_key" => "u/1"
      })

    assert {:ok,
            %{
              "state" => "completed",
              "result" => %{"value" => %{"visits" => 1}, "revision" => ^r}
            }} =
             W.journal_begin(c.worker, get)

    put =
      entry.(%{
        "key" => "write",
        "kind" => "memory_put",
        "store" => "profiles",
        "memory_key" => "u/1",
        "value" => %{"visits" => 2},
        "expected_revision" => r
      })

    assert {:ok, %{"state" => "completed", "result" => %{"written" => true, "revision" => r2}}} =
             W.journal_begin(c.worker, put)

    # Asked again (a lost reply), the recorded results come back: nothing is written twice.
    assert {:ok, %{"result" => %{"written" => true, "revision" => ^r2}}} =
             W.journal_begin(c.worker, put)

    assert {:ok, %{"result" => %{"value" => %{"visits" => 1}}}} = W.journal_begin(c.worker, get)

    stale =
      entry.(%{
        "key" => "again",
        "kind" => "memory_put",
        "store" => "profiles",
        "memory_key" => "u/1",
        "value" => 3,
        "expected_revision" => r
      })

    assert {:ok, %{"result" => %{"written" => false, "revision" => ^r2}}} =
             W.journal_begin(c.worker, stale)

    assert {:ok,
            %{
              "value" => %{"visits" => 2},
              "revision" => ^r2,
              "updated_by" => %{"step_id" => "draft"}
            }} =
             Loom.Client.get_memory(c.app, "profiles", "u/1")

    # Listed from code (recorded) and over HTTP; a put may expire.
    assert {:ok, _} =
             Loom.Client.put_memory(c.app, "profiles", "u/2", %{"visits" => 7}, ttl_ms: 60_000)

    list =
      entry.(%{
        "key" => "list",
        "kind" => "memory_list",
        "store" => "profiles",
        "prefix" => "u/",
        "limit" => 1
      })

    assert {:ok,
            %{
              "state" => "completed",
              "result" => %{"entries" => [%{"key" => "u/1"}], "next" => "u/1"}
            }} =
             W.journal_begin(c.worker, list)

    assert {:ok, %{"entries" => [%{"key" => "u/2", "expires_at_unix_ms" => at}], "next" => nil}} =
             Loom.Client.list_memory(c.app, "profiles", prefix: "u/", after: "u/1")

    assert is_integer(at)

    assert {:ok, %{"deleted" => true}} = Loom.Client.delete_memory(c.app, "profiles", "u/1")

    assert {:ok, %{"value" => nil, "revision" => 0}} =
             Loom.Client.get_memory(c.app, "profiles", "u/1")

    assert {:error, %{status: 403}} = Loom.Client.get_memory(c.worker, "profiles", "u/1")
  end

  test "a remote worker takes rate-limit units, is told to retry and settles usage", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)

    take =
      Map.merge(first, %{
        "key" => "tokens",
        "kind" => "rate_limit",
        "limiter" => "tpm",
        "units" => 6
      })

    assert {:ok, %{"state" => "completed", "result" => %{"units" => 6, "remaining" => 4}}} =
             W.journal_begin(c.worker, take)

    # The grant is recorded: asking again takes nothing more.
    assert {:ok, %{"state" => "completed", "result" => %{"remaining" => 4}}} =
             W.journal_begin(c.worker, take)

    # Two units short at 10 per minute: about 12 s, within the 60 s the worker waits.
    more = %{take | "key" => "more"} |> Map.put("wait_ms", 60_000)
    assert {:ok, %{"state" => "retry", "retry_after_ms" => ms}} = W.journal_begin(c.worker, more)
    assert ms in 11_000..12_000

    settle =
      Map.merge(first, %{
        "key" => "tokens:settle",
        "kind" => "rate_limit_settle",
        "acquired_key" => "tokens",
        "units" => 2
      })

    assert {:ok, %{"state" => "completed", "result" => %{"delta" => -4}}} =
             W.journal_begin(c.worker, settle)

    assert {:ok,
            %{
              "limiters" => [%{"name" => "tpm", "buckets" => [%{"key" => nil, "available" => 8}]}]
            }} =
             Loom.Client.rate_limits(c.app)

    assert {:error, %{status: 403}} = Loom.Client.rate_limits(c.worker)

    # Operators change limiters at runtime; applications cannot.
    ops = %{c.app | token: "ops"}

    change = %{
      "command_id" => "raise",
      "expected_revision" => 0,
      "limiter" => "tpm",
      "limit" => 20,
      "period_ms" => 60_000,
      "partition" => "tenant",
      "reason" => "tier upgrade"
    }

    assert {:error, %{status: 403}} = Loom.Client.set_rate_limit(c.app, change)

    assert {:ok, %{"revision" => 1, "current" => %{"limit" => 20, "partition" => "tenant"}}} =
             Loom.Client.set_rate_limit(ops, change)

    assert {:ok, %{"command_id" => "raise"}} = Loom.Client.rate_limit_result(ops, "raise")

    assert {:ok, %{"revision" => 1, "limiters" => [%{"limit" => 20}]}} =
             Loom.Client.rate_limits(c.app)

    assert {:error,
            %{status: 422, response: %{"error" => %{"code" => "rate_limiter_not_configured"}}}} =
             W.journal_begin(c.worker, %{take | "key" => "other", "limiter" => "nope"})
  end

  test "a remote worker's guarded call waits while its circuit breaker is open", c do
    ops = %{c.app | token: "ops"}

    pause = %{
      "command_id" => "pause",
      "circuit_breaker" => "model",
      "state" => "open",
      "reason" => "incident"
    }

    assert {:error, %{status: 403}} = Loom.Client.set_circuit_breaker(c.app, pause)

    assert {:ok, %{"previous" => "auto", "current" => "open"}} =
             Loom.Client.set_circuit_breaker(ops, pause)

    assert {:ok, %{"command_id" => "pause"}} = Loom.Client.circuit_breaker_result(ops, "pause")

    assert {:ok,
            %{
              "circuit_breakers" => [
                %{"name" => "model", "state" => "open", "override" => "open"}
              ]
            }} =
             Loom.Client.circuit_breakers(c.app)

    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)

    call =
      Map.merge(first, %{
        "key" => "model",
        "effect" => "billable",
        "input" => %{},
        "circuit_breaker" => "model"
      })

    # Within the worker's wait it is told to retry; with none, the step pauses.
    assert {:ok, %{"state" => "retry", "retry_after_ms" => 60_000}} =
             W.journal_begin(c.worker, Map.put(call, "wait_ms", 60_000))

    assert {:ok, %{"state" => "yield"}} = W.journal_begin(c.worker, Map.put(call, "wait_ms", 0))

    # Back to auto: the next call is the probe, and its success closes the breaker.
    resume = %{pause | "command_id" => "resume", "state" => "auto"}
    assert {:ok, %{"current" => "auto"}} = Loom.Client.set_circuit_breaker(ops, resume)
    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, call)

    assert {:ok, %{"circuit_breakers" => [%{"state" => "half_open", "probes_in_flight" => 1}]}} =
             Loom.Client.circuit_breakers(c.app)

    assert {:ok, _} =
             W.journal_commit(
               c.worker,
               Map.merge(first, %{"key" => "model", "outcome" => "completed", "result" => %{}})
             )

    assert {:ok, %{"circuit_breakers" => [%{"state" => "closed"}]}} =
             Loom.Client.circuit_breakers(c.app)
  end

  test "a remote worker's cached call is reused by a later call with the same input", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)
    cache = %{"ttl_ms" => 60_000}

    call =
      Map.merge(first, %{
        "key" => "model-1",
        "effect" => "billable",
        "input" => %{"q" => "x"},
        "cache" => cache
      })

    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, call)

    assert {:ok, _} =
             W.journal_commit(
               c.worker,
               Map.merge(first, %{
                 "key" => "model-1",
                 "outcome" => "completed",
                 "result" => %{"a" => 1}
               })
             )

    assert {:ok, %{"state" => "completed", "result" => %{"a" => 1}, "cached" => true}} =
             W.journal_begin(c.worker, %{call | "key" => "model-2"})

    assert {:error,
            %{
              status: 422,
              response: %{"error" => %{"code" => "cache_requires_read_only_or_billable"}}
            }} =
             W.journal_begin(c.worker, %{
               call
               | "key" => "model-3",
                 "effect" => "uncertain_mutation"
             })

    assert {:ok, %{"cleared" => 1}} = Loom.Client.clear_step_cache(c.app, "call:fixture.draft@1")

    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, %{call | "key" => "model-4"})
  end

  test "a remote worker's call registers its saga undo, and a bad one is refused", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)

    undo = %{
      "operation" => "fixture.draft",
      "operation_version" => "1",
      "input" => %{"amount" => 5}
    }

    call =
      Map.merge(first, %{
        "key" => "charge",
        "effect" => "billable",
        "input" => %{},
        "compensate" => undo
      })

    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, call)

    assert {:ok,
            %{
              "entries" => [
                %{
                  "key" => "charge",
                  "compensate" => %{"operation" => "fixture.draft", "input" => %{"amount" => 5}}
                }
              ]
            }} = Loom.Client.journal(c.app, c.id, "draft")

    assert {:error, %{status: 422, response: %{"error" => %{"code" => "invalid_compensation"}}}} =
             W.journal_begin(c.worker, %{
               call
               | "key" => "other",
                 "compensate" => %{undo | "operation" => "not.registered"}
             })
  end

  test "injected faults cut remote workers off, expire their leases and kill them mid-call", c do
    i = __MODULE__.Instance
    {:ok, _} = Loom.Testing.inject_fault(i, %{kind: :partition, duration_ms: 300})

    assert {:error, %{status: 503}} = W.pending(c.worker, %{"workflow_id" => c.id})
    Process.sleep(350)

    # Killed after the effect ran, before its result was recorded: the commit is
    # refused and the replacement attempt asks for the same call again.
    {:ok, _} = Loom.Testing.inject_fault(i, %{kind: :crash, key: "charge", at: :after_call})
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)
    call = Map.merge(first, %{"key" => "charge", "effect" => "billable", "input" => %{}})
    assert {:ok, %{"state" => "new", "idempotency_key" => key}} = W.journal_begin(c.worker, call)
    commit = Map.merge(first, %{"key" => "charge", "outcome" => "completed", "result" => %{}})

    assert {:error, %{status: 409, response: %{"error" => %{"code" => "lease_expired"}}}} =
             W.journal_commit(c.worker, commit)

    # The replacement's lease is lost as soon as it starts: a zombie worker.
    {:ok, _} = Loom.Testing.inject_fault(i, %{kind: :lose_lease, step: "draft", attempt: 2})
    second = claim(c, 2)
    assert {:ok, _} = W.start(c.worker, second)

    assert {:error, %{status: 409, response: %{"error" => %{"code" => "lease_expired"}}}} =
             W.journal_begin(
               c.worker,
               Map.merge(second, Map.take(call, ["key", "effect", "input"]))
             )

    third = claim(c, 3)
    assert {:ok, _} = W.start(c.worker, third)

    assert {:ok, %{"state" => "new", "idempotency_key" => ^key}} =
             W.journal_begin(
               c.worker,
               Map.merge(third, Map.take(call, ["key", "effect", "input"]))
             )

    assert Enum.all?(Loom.Testing.faults(i), &(&1.fired == 1 or &1.kind == :partition))
  end

  test "a report that arrives just after its lease lapsed leaves the step to a new attempt", c do
    {:ok, _} =
      Loom.Testing.inject_fault(__MODULE__.Instance, %{
        kind: :lose_lease,
        step: "draft",
        attempt: 1
      })

    first = claim(c, 1)
    # Hold the engine's watcher back, so the report is there when it sees the lapse.
    watcher = hold_watcher(first["attempt_id"])
    assert {:ok, _} = W.start(c.worker, first)
    Process.sleep(5)

    done = %{"outcome" => "completed", "output" => %{"by" => 1}, "receipt_ref" => "late"}
    late = Map.merge(first, done)
    assert {:ok, %{"requires_reconciliation" => true}} = W.complete(c.worker, late)
    :erlang.resume_process(watcher)

    second = claim(c, 2)
    assert {:ok, _} = W.start(c.worker, second)

    assert {:ok, %{"requires_reconciliation" => false}} =
             W.complete(c.worker, Map.merge(second, %{done | "output" => %{"by" => 2}}))

    run =
      eventually(fn ->
        {:ok, run} = Loom.Client.get(c.app, c.id)
        run["status"] == "completed" && run
      end)

    assert [%{"output" => %{"by" => 2}}] = run["steps"]
  end

  test "a remote worker spawns a child and joins it after yielding", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)

    spawn =
      Map.merge(first, %{
        "key" => "c1",
        "kind" => "spawn",
        "child" => "leaf",
        "input" => %{"n" => 1}
      })

    assert {:ok, %{"state" => "completed", "result" => %{"workflow_id" => child}}} =
             W.journal_begin(c.worker, spawn)

    assert {:ok, %{"state" => "completed", "result" => %{"workflow_id" => ^child}}} =
             W.journal_begin(c.worker, spawn)

    join = Map.merge(first, %{"key" => "all", "kind" => "join", "keys" => ["c1"]})
    assert {:ok, %{"state" => "yield"}} = W.journal_begin(c.worker, join)
    assert {:ok, _} = W.complete(c.worker, yielded(first, "all"))

    leaf = claim(%{c | id: child}, 1)
    assert {:ok, _} = W.start(c.worker, leaf)

    leaf_done =
      Map.merge(leaf, %{
        "outcome" => "completed",
        "output" => %{"n" => 1},
        "receipt_ref" => "leaf"
      })

    assert {:ok, _} = W.complete(c.worker, leaf_done)

    second = claim(c, 2)
    assert {:ok, _} = W.start(c.worker, second)
    resumed = %{join | "attempt_id" => second["attempt_id"], "claim_id" => second["claim_id"]}

    assert {:ok,
            %{
              "state" => "completed",
              "result" => %{"c1" => %{"status" => "completed", "workflow_id" => ^child}}
            }} =
             W.journal_begin(c.worker, resumed)

    done =
      Map.merge(second, %{"outcome" => "completed", "output" => %{}, "receipt_ref" => "parent"})

    assert {:ok, _} = W.complete(c.worker, done)
    eventually(fn -> match?({:ok, %{"status" => "completed"}}, Loom.Client.get(c.app, c.id)) end)
  end

  test "an operator completes a remote step stuck at a wait", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)

    wait =
      Map.merge(first, %{
        "key" => "hold",
        "kind" => "wait",
        "signal_name" => "go",
        "timeout_ms" => 600_000
      })

    assert {:ok, %{"state" => "yield"}} = W.journal_begin(c.worker, wait)
    assert {:ok, _} = W.complete(c.worker, yielded(first, "hold"))

    eventually(fn ->
      match?(
        {:ok, %{"steps" => [%{"status" => "waiting_signal"}]}},
        Loom.Client.get(c.app, c.id)
      )
    end)

    body = %{
      "command_id" => "unstick",
      "step_id" => "draft",
      "outcome" => "completed",
      "output" => %{"by" => "operator"},
      "reason" => "the signal was lost"
    }

    assert {:ok, %{"accepted" => true}} = Loom.Client.resolve_step(c.app, c.id, body)
    eventually(fn -> match?({:ok, %{"status" => "completed"}}, Loom.Client.get(c.app, c.id)) end)
    {:ok, run} = Loom.Client.get(c.app, c.id)
    assert hd(run["steps"])["output"] == %{"by" => "operator"}

    assert {:error, %{status: 422, response: %{"error" => %{"code" => code}}}} =
             Loom.Client.resolve_step(c.app, c.id, %{body | "command_id" => "again"})

    assert code == "workflow_not_active"

    assert {:error, %{status: 422}} =
             Loom.Client.resolve_step(c.app, c.id, %{body | "outcome" => "maybe"})
  end

  test "a remote worker waits for the first of a signal, a message or an event", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)

    turn =
      Map.merge(first, %{
        "key" => "turn",
        "kind" => "wait_any",
        "timeout_ms" => 600_000,
        "branches" => [
          %{"name" => "reply", "message" => true},
          %{"name" => "ok", "signal" => "approved"},
          %{
            "name" => "paid",
            "event" => "order.paid",
            "filter" => [%{"path" => ["order"], "equals" => "o1"}]
          }
        ]
      })

    assert {:ok, %{"state" => "yield"}} = W.journal_begin(c.worker, turn)
    assert {:ok, _} = W.complete(c.worker, yielded(first, "turn"))

    eventually(fn ->
      match?({:ok, %{"steps" => [%{"status" => "waiting_signal"}]}}, Loom.Client.get(c.app, c.id))
    end)

    assert {:ok, _} =
             Loom.Client.send_message(c.app, c.id, %{"message_id" => "m1", "value" => "hello"})

    second = claim(c, 2)
    assert {:ok, _} = W.start(c.worker, second)
    resumed = %{turn | "attempt_id" => second["attempt_id"], "claim_id" => second["claim_id"]}

    assert {:ok,
            %{
              "state" => "completed",
              "result" => %{"name" => "reply", "value" => %{"value" => "hello"}}
            }} =
             W.journal_begin(c.worker, resumed)

    # A malformed set of branches is refused.
    bad = %{
      resumed
      | "key" => "bad",
        "branches" => [%{"name" => "x", "signal" => "a", "message" => true}]
    }

    assert {:error, %{status: 422}} = W.journal_begin(c.worker, bad)
  end

  test "a remote worker scores its run once", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)

    score =
      Map.merge(first, %{
        "key" => "check",
        "kind" => "score",
        "name" => "quality",
        "value" => 0.75,
        "comment" => "ok"
      })

    assert {:ok, %{"state" => "completed", "result" => %{"recorded" => true}}} =
             W.journal_begin(c.worker, score)

    assert {:ok, %{"state" => "completed"}} = W.journal_begin(c.worker, score)

    assert {:error, %{status: 422, response: %{"error" => %{"code" => "journal_divergence"}}}} =
             W.journal_begin(c.worker, %{score | "value" => 0.1})

    {:ok, run} = Loom.Client.get(c.app, c.id)

    assert [%{"name" => "quality", "value" => 0.75, "source" => %{"step_id" => "draft"}}] =
             run["scores"]
  end

  test "a breakpoint set over HTTP pauses a remote worker before a matching call", c do
    bps = %{
      "command_id" => "bp",
      "breakpoints" => [%{"step_id" => "draft", "key_prefix" => "tool/refund/"}]
    }

    assert {:ok, %{"accepted" => true}} = Loom.Client.set_breakpoints(c.app, c.id, bps)

    assert {:error, %{status: 422, response: %{"error" => %{"code" => "unknown_step"}}}} =
             Loom.Client.set_breakpoints(c.app, c.id, %{
               bps
               | "command_id" => "bad",
                 "breakpoints" => [%{"step_id" => "x"}]
             })

    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)

    call = fn attempt, key ->
      Map.merge(attempt, %{"key" => key, "effect" => "read_only", "input" => %{}})
    end

    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, call.(first, "tool/search/1"))

    assert {:ok, _} =
             W.journal_commit(
               c.worker,
               Map.merge(first, %{
                 "key" => "tool/search/1",
                 "outcome" => "completed",
                 "result" => 1
               })
             )

    # The refund call hits the breakpoint: the run pauses and the worker yields.
    assert {:ok, %{"state" => "yield"}} = W.journal_begin(c.worker, call.(first, "tool/refund/1"))
    assert {:ok, _} = W.complete(c.worker, yielded(first, "tool/refund/1#pause:x"))

    {:ok, run} = Loom.Client.get(c.app, c.id)

    assert %{
             "status" => "paused",
             "pause" => %{"breakpoint" => %{"key" => "tool/refund/1"}},
             "breakpoints" => []
           } = run

    assert {:ok, _} =
             Loom.Client.unpause(c.app, c.id, %{"command_id" => "go", "reason" => "checked"})

    second = claim(c, 2)
    assert {:ok, _} = W.start(c.worker, second)

    assert {:ok, %{"state" => "completed"}} =
             W.journal_begin(c.worker, call.(second, "tool/search/1"))

    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, call.(second, "tool/refund/1"))
  end

  test "an operator wakes a remote worker's sleep now over HTTP", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)
    nap = Map.merge(first, %{"key" => "nap", "kind" => "sleep", "duration_ms" => 3_000_000})
    assert {:ok, %{"state" => "yield"}} = W.journal_begin(c.worker, nap)
    assert {:ok, _} = W.complete(c.worker, yielded(first, "nap"))

    eventually(fn ->
      match?({:ok, %{"steps" => [%{"status" => "sleeping"}]}}, Loom.Client.get(c.app, c.id))
    end)

    body = %{"command_id" => "wake", "step_id" => "draft", "delay_ms" => 0, "reason" => "go on"}

    assert {:ok, %{"accepted" => true, "deadline_unix_ms" => _}} =
             Loom.Client.reschedule_timer(c.app, c.id, body)

    # The step resumes with a new attempt, which gets the sleep back as done.
    second = claim(c, 2)
    assert {:ok, _} = W.start(c.worker, second)
    resumed = %{nap | "attempt_id" => second["attempt_id"], "claim_id" => second["claim_id"]}
    assert {:ok, %{"state" => "completed"}} = W.journal_begin(c.worker, resumed)

    assert {:error, %{status: 422, response: %{"error" => %{"code" => "step_not_waiting"}}}} =
             Loom.Client.reschedule_timer(c.app, c.id, %{body | "command_id" => "again"})

    assert {:error, %{status: 422}} =
             Loom.Client.reschedule_timer(
               c.app,
               c.id,
               Map.delete(%{body | "command_id" => "x"}, "delay_ms")
             )
  end

  test "a remote worker's wait refuses signals its schema does not accept", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)
    schema = %{"type" => "object", "required" => ["approved"]}

    wait =
      Map.merge(first, %{
        "key" => "approval",
        "kind" => "wait",
        "signal_name" => "approved",
        "timeout_ms" => 600_000,
        "signal_schema" => schema
      })

    assert {:ok, %{"state" => "yield"}} = W.journal_begin(c.worker, wait)
    assert {:ok, _} = W.complete(c.worker, yielded(first, "approval"))

    {:ok, run} =
      eventually(fn ->
        case Loom.Client.get(c.app, c.id) do
          {:ok, %{"steps" => [%{"status" => "waiting_signal"}]}} = ok -> ok
          _ -> false
        end
      end)

    signal = %{
      "command_id" => "bad",
      "expected_revision" => run["revision"],
      "step_id" => "draft",
      "signal_name" => "approved",
      "value" => %{"other" => 1}
    }

    assert {:error, %{status: 422, response: %{"error" => %{"code" => "signal_schema_mismatch"}}}} =
             Loom.Client.signal(c.app, c.id, signal)

    assert {:ok, _} =
             Loom.Client.signal(c.app, c.id, %{
               signal
               | "command_id" => "good",
                 "value" => %{"approved" => true}
             })

    second = claim(c, 2)
    assert {:ok, _} = W.start(c.worker, second)
    resumed = %{wait | "attempt_id" => second["attempt_id"], "claim_id" => second["claim_id"]}

    assert {:ok, %{"state" => "completed", "result" => %{"approved" => true}}} =
             W.journal_begin(c.worker, resumed)

    bad = %{resumed | "key" => "bad", "signal_schema" => %{"type" => 7}}
    assert {:error, %{status: 422}} = W.journal_begin(c.worker, bad)
  end

  test "a recorded remote step is replay-checked over HTTP", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)

    call =
      Map.merge(first, %{"key" => "search", "effect" => "read_only", "input" => %{"q" => 1.5}})

    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, call)

    assert {:ok, _} =
             W.journal_commit(
               c.worker,
               Map.merge(first, %{"key" => "search", "outcome" => "completed", "result" => [1, 2]})
             )

    wait =
      Map.merge(first, %{
        "key" => "approval",
        "kind" => "wait",
        "signal_name" => "go",
        "timeout_ms" => 600_000
      })

    assert {:ok, %{"state" => "yield"}} = W.journal_begin(c.worker, wait)
    assert {:ok, _} = W.complete(c.worker, yielded(first, "approval"))

    assert {:ok,
            %{
              "envelope" => %{"workflow_id" => id, "input" => _},
              "step_status" => "waiting_signal"
            }} =
             eventually(fn ->
               case Loom.Client.replay_step(c.app, c.id, "draft") do
                 {:ok, %{"step_status" => "waiting_signal"}} = ok -> ok
                 _ -> false
               end
             end)

    assert id == c.id
    request = Map.take(call, ["key", "effect", "input"])
    check = &Loom.Client.replay_check(c.app, c.id, "draft", &1)

    assert {:ok, %{"state" => "completed", "result" => [1, 2]}} =
             check.(%{"requested" => [], "request" => request})

    assert {:ok,
            %{
              "state" => "stop",
              "reason" => "diverged",
              "divergence" => %{"key" => "search", "reason" => "input_changed"}
            }} =
             check.(%{"requested" => [], "request" => %{request | "input" => %{"q" => 2}}})

    assert {:ok, %{"state" => "stop", "reason" => "frontier", "key" => "approval"}} =
             check.(%{
               "requested" => ["search"],
               "request" => Map.take(wait, ["key", "kind", "signal_name", "timeout_ms"])
             })

    assert {:ok, %{"status" => "ok", "divergences" => []}} =
             check.(%{"requested" => ["search"], "done" => true})

    assert {:error, %{status: 422}} =
             check.(%{"requested" => [], "request" => %{"key" => "x", "bogus" => 1}})

    assert {:error, %{status: 404}} = Loom.Client.replay_step(c.app, c.id, "nope")
  end

  test "a remote worker's call retries after it raises, by its own policy", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)
    policy = %{"max_attempts" => 2, "initial_delay_ms" => 200}
    call = Map.merge(first, %{"key" => "send", "effect" => "read_only", "input" => %{}})
    flaky = Map.merge(call, %{"retry" => policy, "wait_ms" => 5000})
    raised = %{"type" => "Timeout", "message" => "provider down"}
    commit = Map.merge(first, %{"key" => "send", "outcome" => "retry", "result" => raised})

    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, flaky)

    assert {:ok, %{"state" => "retry", "retry_after_ms" => 200}} =
             W.journal_commit(c.worker, commit)

    # A resent commit counts once; asking again before the backoff passed waits.
    assert {:ok, %{"state" => "retry"}} = W.journal_commit(c.worker, commit)
    assert {:ok, %{"state" => "retry", "retry_after_ms" => ms}} = W.journal_begin(c.worker, flaky)
    Process.sleep(ms)
    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, flaky)

    assert {:ok,
            %{
              "state" => "failed",
              "result" => %{"reason" => "retries_exhausted", "tries" => 2, "error" => ^raised}
            }} =
             W.journal_commit(c.worker, commit)

    # A long backoff pauses the step; a policy on an uncertain mutation is refused.
    long =
      Map.merge(call, %{
        "key" => "slow",
        "retry" => %{"max_attempts" => 3, "initial_delay_ms" => 60_000}
      })

    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, long)

    assert {:ok, %{"state" => "yield"}} =
             W.journal_commit(c.worker, %{commit | "key" => "slow"})

    bad = %{long | "key" => "bad", "effect" => "uncertain_mutation"}

    assert {:error, %{status: 422, response: %{"error" => %{"code" => "invalid_retry_policy"}}}} =
             W.journal_begin(c.worker, bad)

    assert {:ok, _} = W.complete(c.worker, yielded(first, "slow#retry"))

    eventually(fn ->
      match?({:ok, %{"steps" => [%{"status" => "sleeping"}]}}, Loom.Client.get(c.app, c.id))
    end)
  end

  # A worker that died: Loom replaces the attempt, as it does when a lease lapses.
  defp lost(attempt),
    do:
      Map.merge(attempt, %{
        "outcome" => "uncertain",
        "output" => %{"reason" => "executor_failed"},
        "receipt_ref" => "lost"
      })

  test "a failed call waits as long as the provider asked, also on a replacement worker", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)
    policy = %{"max_attempts" => 3, "initial_delay_ms" => 10}
    fields = %{"key" => "model", "effect" => "read_only", "input" => %{}}
    call = Map.merge(fields, %{"retry" => policy, "wait_ms" => 5000})
    limited = %{"type" => "RateLimited", "message" => "429"}

    commit =
      &Map.merge(&1, %{
        "key" => "model",
        "outcome" => "retry",
        "result" => limited,
        "retry_after_ms" => &2
      })

    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, Map.merge(first, call))

    # Only a whole number of milliseconds up to a day, and only on a retry.
    for bad <- [-1, 86_400_001, 1.5, "5"],
        do: assert({:error, %{status: 422}} = W.journal_commit(c.worker, commit.(first, bad)))

    assert {:error, %{status: 422}} =
             W.journal_commit(c.worker, %{commit.(first, 5) | "outcome" => "completed"})

    # Longer than the policy's 10 ms; the refused commits did not count as tries.
    asked = System.monotonic_time(:millisecond)

    assert {:ok, %{"state" => "retry", "retry_after_ms" => 2500}} =
             W.journal_commit(c.worker, commit.(first, 2500))

    assert {:ok, %{"entries" => [%{"tries" => 1}]}} = Loom.Client.journal(c.app, c.id, "draft")

    # The worker dies while it waits: its replacement waits out the rest.
    assert {:ok, _} = W.complete(c.worker, lost(first))
    second = claim(c, 2)
    assert {:ok, _} = W.start(c.worker, second)

    assert {:ok, %{"state" => "retry", "retry_after_ms" => left}} =
             W.journal_begin(c.worker, Map.merge(second, call))

    assert left in 1..2500
    Process.sleep(left)
    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, Map.merge(second, call))
    assert System.monotonic_time(:millisecond) - asked >= 2500

    # The policy's own backoff applies when it is longer.
    assert {:ok, %{"state" => "retry", "retry_after_ms" => 20}} =
             W.journal_commit(c.worker, commit.(second, 1))
  end

  test "a worker lost right after a call's long wait began does not cut it short", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)

    call = %{
      "key" => "model",
      "effect" => "read_only",
      "input" => %{},
      "retry" => %{"max_attempts" => 3, "initial_delay_ms" => 10},
      "wait_ms" => 100
    }

    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, Map.merge(first, call))

    assert {:ok, %{"state" => "yield"}} =
             W.journal_commit(
               c.worker,
               Map.merge(first, %{
                 "key" => "model",
                 "outcome" => "retry",
                 "result" => %{},
                 "retry_after_ms" => 2000
               })
             )

    asked = System.monotonic_time(:millisecond)

    # It never reports the pause. The replacement is told to pause too.
    assert {:ok, _} = W.complete(c.worker, lost(first))
    second = claim(c, 2)
    assert {:ok, _} = W.start(c.worker, second)
    assert {:ok, %{"state" => "yield"}} = W.journal_begin(c.worker, Map.merge(second, call))
    assert {:ok, _} = W.complete(c.worker, yielded(second, "model"))

    third = claim(c, 3)
    assert System.monotonic_time(:millisecond) - asked >= 1900
    assert {:ok, _} = W.start(c.worker, third)
    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, Map.merge(third, call))
  end

  test "a remote worker asks a question that a person answers over HTTP", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)
    schema = %{"type" => "object", "required" => ["approved"]}

    ask =
      Map.merge(first, %{
        "key" => "refund",
        "kind" => "ask",
        "question" => %{"amount" => 120},
        "answer_schema" => schema,
        "timeout_ms" => 600_000
      })

    assert {:ok, %{"state" => "yield"}} = W.journal_begin(c.worker, ask)
    assert {:ok, _} = W.complete(c.worker, yielded(first, "refund"))

    {:ok, run} =
      eventually(fn ->
        case Loom.Client.get(c.app, c.id) do
          {:ok, %{"questions" => [%{"key" => "refund"}]}} = ok -> ok
          _ -> false
        end
      end)

    assert [%{"question" => %{"amount" => 120}, "answer_schema" => ^schema, "step_id" => "draft"}] =
             run["questions"]

    body = %{"command_id" => "yes", "step_id" => "draft", "answer" => %{"approved" => true}}

    assert {:error, %{status: 422, response: %{"error" => %{"code" => "answer_schema_mismatch"}}}} =
             Loom.Client.answer(c.app, c.id, %{body | "answer" => %{}, "command_id" => "bad"})

    assert {:error, %{status: 422, response: %{"error" => %{"code" => "question_not_waiting"}}}} =
             Loom.Client.answer(
               c.app,
               c.id,
               Map.merge(body, %{"command_id" => "k", "key" => "x"})
             )

    assert {:ok, %{"accepted" => true}} = Loom.Client.answer(c.app, c.id, body)

    second = claim(c, 2)
    assert {:ok, _} = W.start(c.worker, second)
    resumed = %{ask | "attempt_id" => second["attempt_id"], "claim_id" => second["claim_id"]}

    assert {:ok, %{"state" => "completed", "result" => %{"approved" => true}}} =
             W.journal_begin(c.worker, resumed)

    # A bad answer schema is refused when the question is asked.
    bad = %{resumed | "key" => "bad", "answer_schema" => %{"type" => 7}}
    assert {:error, %{status: 422}} = W.journal_begin(c.worker, bad)

    done =
      Map.merge(second, %{"outcome" => "completed", "output" => %{}, "receipt_ref" => "done"})

    assert {:ok, _} = W.complete(c.worker, done)
    eventually(fn -> match?({:ok, %{"status" => "completed"}}, Loom.Client.get(c.app, c.id)) end)
  end

  test "a remote worker's call output is checked against its output_schema", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)
    schema = %{"type" => "object", "required" => ["answer"]}

    call =
      Map.merge(first, %{
        "key" => "ask",
        "kind" => "call",
        "effect" => "read_only",
        "input" => nil,
        "output_schema" => schema
      })

    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, call)

    commit =
      Map.merge(first, %{"key" => "ask", "outcome" => "completed", "result" => %{"other" => 1}})

    assert {:ok, %{"state" => "failed", "result" => refused}} = W.journal_commit(c.worker, commit)

    assert %{
             "reason" => "output_schema_mismatch",
             "path" => ["answer"],
             "output" => %{"other" => 1}
           } = refused

    # A resent commit gets the same answer; the entry replays as that failure.
    assert {:ok, %{"state" => "failed", "result" => ^refused}} =
             W.journal_commit(c.worker, commit)

    assert {:ok, %{"state" => "failed", "result" => ^refused}} = W.journal_begin(c.worker, call)

    good = %{call | "key" => "ask#2"}
    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, good)

    assert {:ok, %{"state" => "completed"}} =
             W.journal_commit(c.worker, %{
               commit
               | "key" => "ask#2",
                 "result" => %{"answer" => "x"}
             })

    assert {:error, %{status: 422}} =
             W.journal_begin(c.worker, %{
               call
               | "key" => "x",
                 "output_schema" => %{"type" => "colour"}
             })
  end

  test "a remote worker's patch marker is answered once and recorded", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)
    patch = Map.merge(first, %{"key" => "patch:dedupe", "kind" => "patch"})

    # A fresh step takes the patched code; asking again returns the recorded answer.
    assert {:ok, %{"state" => "completed", "result" => true}} = W.journal_begin(c.worker, patch)
    assert {:ok, %{"state" => "completed", "result" => true}} = W.journal_begin(c.worker, patch)

    # A call recorded after it, then a second attempt that has not replayed it:
    # a new marker there is false, since the step already went past that point.
    call =
      Map.merge(first, %{
        "key" => "later",
        "kind" => "call",
        "effect" => "read_only",
        "input" => 1
      })

    assert {:ok, %{"state" => "new"}} = W.journal_begin(c.worker, call)

    commit = Map.merge(first, %{"key" => "later", "outcome" => "completed", "result" => 2})
    assert {:ok, _} = W.journal_commit(c.worker, commit)

    wait =
      Map.merge(first, %{
        "key" => "hold",
        "kind" => "wait",
        "signal_name" => "go",
        "timeout_ms" => 60_000
      })

    assert {:ok, %{"state" => "yield"}} = W.journal_begin(c.worker, wait)
    assert {:ok, _} = W.complete(c.worker, yielded(first, "hold"))

    # The step waits once the yield is recorded; then the signal resumes it.
    eventually(fn ->
      {:ok, run} = Loom.Client.get(c.app, c.id)

      match?(
        {:ok, _},
        Loom.Client.signal(c.app, c.id, %{
          "command_id" => "go-#{run["revision"]}",
          "expected_revision" => run["revision"],
          "step_id" => "draft",
          "signal_name" => "go",
          "value" => nil
        })
      )
    end)

    second = claim(c, 2)
    assert {:ok, _} = W.start(c.worker, second)
    ids = %{"attempt_id" => second["attempt_id"], "claim_id" => second["claim_id"]}
    assert {:ok, %{"result" => true}} = W.journal_begin(c.worker, Map.merge(patch, ids))

    assert {:ok, %{"state" => "completed", "result" => false}} =
             W.journal_begin(c.worker, Map.merge(%{patch | "key" => "patch:newer"}, ids))
  end

  test "a remote worker starts a detached run that outlives the cancelled parent", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)

    detached =
      Map.merge(first, %{
        "key" => "bg",
        "kind" => "spawn",
        "child" => "leaf",
        "input" => %{"n" => 1},
        "detached" => true
      })

    assert {:ok, %{"state" => "completed", "result" => %{"workflow_id" => run}}} =
             W.journal_begin(c.worker, detached)

    # The same key without `detached` is another entry: a divergence.
    assert {:error, %{response: %{"error" => %{"code" => "journal_divergence"}}}} =
             W.journal_begin(c.worker, Map.delete(detached, "detached"))

    assert {:error, %{status: 422}} =
             W.journal_begin(c.worker, %{detached | "key" => "x", "detached" => "yes"})

    join = Map.merge(first, %{"key" => "all", "kind" => "join", "keys" => ["bg"]})

    assert {:error, %{response: %{"error" => %{"code" => "join_unknown_child"}}}} =
             W.journal_begin(c.worker, join)

    {:ok, parent} = Loom.Client.get(c.app, c.id)

    assert {:ok, _} =
             Loom.Client.cancel(c.app, c.id, %{
               "command_id" => "stop",
               "expected_revision" => parent["revision"],
               "reason" => "done"
             })

    eventually(fn -> match?({:ok, %{"status" => "cancelled"}}, Loom.Client.get(c.app, c.id)) end)

    assert {:ok, %{"status" => status, "started_by" => started}} = Loom.Client.get(c.app, run)
    assert status in ["running", "completed"]
    assert started == %{"workflow_id" => c.id, "step_id" => "draft", "key" => "bg"}
  end

  test "a remote worker streams entries that applications read as JSON and SSE pages", c do
    first = claim(c, 1)

    assert {:error, %{status: 409}} =
             W.stream_emit(c.worker, Map.merge(first, %{"channel" => "tokens", "data" => 1}))

    assert {:ok, _} = W.start(c.worker, first)

    for text <- ["a", "b"] do
      assert {:ok, %{"sequence" => _}} =
               W.stream_emit(
                 c.worker,
                 Map.merge(first, %{"channel" => "tokens", "data" => %{"t" => text}})
               )
    end

    assert {:ok,
            %{
              "entries" => [%{"sequence" => 1}, %{"sequence" => 2, "data" => %{"t" => "b"}}],
              "complete" => false
            }} =
             Loom.Client.stream(c.app, c.id)

    assert {:ok, %{"entries" => [%{"sequence" => 2}], "next_after" => 2}} =
             Loom.Client.stream(c.app, c.id, after: 1)

    assert {:error, %{status: 403}} = Loom.Client.stream(c.worker, c.id)

    {:ok, response} =
      :httpc.request(
        :get,
        {~c"#{c.app.url}/v1/runs/#{c.id}/stream?after=1",
         [{~c"authorization", ~c"Bearer app"}, {~c"accept", ~c"text/event-stream"}]},
        [],
        []
      )

    {{_, 200, _}, _, body} = response
    assert to_string(body) =~ "id: 2\nevent: tokens\n"
    assert to_string(body) =~ "event: loom_stream_page"
  end

  test "a request reaches a remote step waiting in code and returns its response", c do
    first = claim(c, 1)
    assert {:ok, _} = W.start(c.worker, first)

    wait =
      Map.merge(first, %{
        "key" => "q1",
        "kind" => "wait",
        "signal_name" => "question",
        "timeout_ms" => 30_000
      })

    assert {:ok, %{"state" => "yield"}} = W.journal_begin(c.worker, wait)
    assert {:ok, _} = W.complete(c.worker, yielded(first, "q1"))

    eventually(fn ->
      match?({:ok, %{"steps" => [%{"status" => "waiting_signal"}]}}, Loom.Client.get(c.app, c.id))
    end)

    body = %{
      "request_id" => "r1",
      "step_id" => "draft",
      "name" => "question",
      "value" => %{"q" => "hi"},
      "timeout_ms" => 10_000
    }

    asking = Task.async(fn -> Loom.Client.send_request(c.app, c.id, body) end)

    second = claim(c, 2)
    assert {:ok, _} = W.start(c.worker, second)
    resumed = %{wait | "attempt_id" => second["attempt_id"], "claim_id" => second["claim_id"]}

    assert {:ok, %{"state" => "completed", "result" => %{"q" => "hi"}}} =
             W.journal_begin(c.worker, resumed)

    answer = Map.merge(second, %{"key" => "q1", "kind" => "respond", "input" => %{"a" => "HI"}})
    assert {:ok, _} = W.journal_begin(c.worker, answer)

    assert {:ok, %{"response" => %{"a" => "HI"}}} = Task.await(asking, 12_000)

    # The step runs and does not wait again: a new request is queued meanwhile.
    later = %{body | "request_id" => "r2", "timeout_ms" => 300}

    assert {:error, %{status: 504, response: %{"error" => %{"code" => "request_timeout"}}}} =
             Loom.Client.send_request(c.app, c.id, later)

    assert {:ok, _} =
             W.complete(
               c.worker,
               Map.merge(second, %{
                 "outcome" => "completed",
                 "output" => %{},
                 "receipt_ref" => "done"
               })
             )

    assert {:error, %{status: 409, response: %{"error" => %{"code" => "request_not_accepted"}}}} =
             Loom.Client.send_request(c.app, c.id, later)
  end

  # Suspend the process waiting on an attempt, between two of its looks at the store.
  defp hold_watcher(attempt_id) do
    idle = {:current_function, {:loom_remote_wake, :pause, 1}}

    eventually(fn ->
      with [pid] <- :pg.get_members(:loom_remote_wake, {:attempt, attempt_id}),
           ^idle <- Process.info(pid, :current_function),
           true <- :erlang.suspend_process(pid) do
        if Process.info(pid, :current_function) == idle do
          pid
        else
          :erlang.resume_process(pid)
          false
        end
      else
        _ -> false
      end
    end)
  end

  defp leaf do
    Loom.Workflow.new("leaf",
      definition_version: "1",
      policy_version: "1",
      limits: %{
        max_steps: 4,
        max_attempts: 1,
        max_duration_ms: 60_000,
        max_output_bytes: 4096,
        max_cost_microunits: 0
      }
    )
    |> Loom.Workflow.operation("leaf", "fixture.draft", "1")
  end

  defp claim(c, generation) do
    attempt =
      eventually(fn ->
        case W.pending(c.worker, %{"workflow_id" => c.id}) do
          {:ok, %{"attempts" => [a | _]}} -> a
          _ -> false
        end
      end)

    command = %{
      "workflow_id" => c.id,
      "attempt_id" => attempt["attempt_id"],
      "claim_id" => "claim-" <> attempt["attempt_id"]
    }

    assert {:ok, %{"envelope" => %{"generation" => ^generation}}} = W.claim(c.worker, command)
    command
  end

  defp eventually(fun, tries \\ 300)
  defp eventually(_, 0), do: flunk("condition timed out")

  defp eventually(fun, tries) do
    case fun.() do
      false ->
        Process.sleep(10)
        eventually(fun, tries - 1)

      value ->
        value
    end
  end
end
