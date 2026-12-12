# Loom Python worker SDK

`loom-worker` runs Python handlers for Loom's remote operations over the HTTP worker
protocol. It uses only the Python standard library (3.9+). Journaled handlers record
each model or tool call, so a later attempt reuses completed work instead of
repeating it, and they can sleep, wait for signals and start child runs without
holding a worker.

## Install

```sh
python3 -m pip install loom-worker              # a release, from PyPI
python3 -m pip install ./packages/loom_python   # from this checkout
```

## Register operations in the host

Handlers serve operations that the Loom host registers with `dispatch: :remote`.
Journaling needs the host's attestation that every external effect goes through the
journal:

```elixir
operations: %{
  {"agent.research", "1"} =>
    %{module: MyApp.Remote, options: %{}, effect: :billable, dispatch: :remote, journaled: true}
}
```

Give the worker a credential with only the `:worker` service role.

## Write a handler

```python
from loom_worker import Client, Failed, Worker

def research(ctx):
    question = ctx.workflow_input["question"]
    plan = ctx.step("plan", "billable", lambda: llm.plan(question), input={"q": question})
    docs = [ctx.step(f"search/{i}", "read_only", lambda q=q: search(q)) for i, q in enumerate(plan["queries"])]
    ctx.sleep("cool-down", 60_000)                      # frees this worker
    approved, decision = ctx.wait("review", "approved", 86_400_000)
    if not approved:
        raise Failed({"reason": "review timed out"}, retryable=False)
    for i, doc in enumerate(docs):
        ctx.spawn(f"summary/{i}", "summarize", {"doc": doc})   # declared in the step's spawn
    summaries = ctx.join("summaries", [f"summary/{i}" for i in range(len(docs))])
    return {"answer": ctx.step("answer", "billable", lambda: llm.answer(question, summaries))}

worker = Worker(Client("https://loom.example", token=lambda: read_worker_token()),
                {("agent.research", "1"): research})
worker.run(stop_event)  # idle discovery waits for new work (wait_ms, default 5000)
```

| Call | What it does |
| --- | --- |
| `ctx.step(key, effect, fn, input=None)` | Runs `fn` once and records its JSON result; later attempts get the recorded result. `effect` is `read_only`, `billable`, `idempotent_mutation` or `uncertain_mutation`. Raise `StepFailure(result)` inside `fn` to record a failure (raised as `StepError`). |
| `ctx.step(key, effect, fn, compensate={"operation", "version", "input"})` | Registers the call's [saga](../../docs/execution-primitives.md#sagas-undo-completed-work) undo: if the run fails, is cancelled or rejected after the call completed (or with an uncertain outcome), a compensation run calls that operation, newest undo first. |
| `ctx.sleep(key, duration_ms)` | Pauses the step without holding the worker. |
| `ctx.sleep_until(key, when)` | Pauses until a `datetime` or Unix milliseconds, at most a year away; the time is recorded, so replays match. |
| `ctx.rate_limit(key, limiter, units=1, limit_key=None, wait_ms=10000)` | Takes units from a [shared rate limiter](../../docs/execution-primitives.md#shared-rate-limits) before a call; waits in the worker up to `wait_ms`, then pauses the step until they refill. Returns `{"units", "remaining"}`; replays reuse the grant. |
| `ctx.settle_rate_limit(acquired_key, used_units)` | Refunds or charges the difference between acquired and used units, once. |
| `ctx.log(level, message, **fields)` | Appends a structured log line to the run's output stream (channel `log`). |
| `ctx.map(key, items, fn, effect, concurrency=8)`, `ctx.parallel({key: fn})`, `ctx.fan_out(key, name, inputs)` | Many journaled calls at once, bounded and replayed per item; one child run per input, joined ([parallel calls](../../docs/execution-primitives.md#parallel-calls-in-code)). |
| `ctx.wait(key, signal_name, timeout_ms, schema=None)` | Pauses until a signal for this step arrives; returns `(True, value)` or `(False, None)`. With `schema`, Loom refuses signals that do not satisfy it ([schemas](../../docs/execution-primitives.md#signal-and-message-schemas)). |
| `ctx.continue_as_new(input)` | Starts a run of the same definition with `input` (fresh deadline and journal) and ends the handler; the step completes with `{"continued_as": id}`. For sessions that would outgrow one run. |
| `ctx.set_metadata(key, value)`, `ctx.update_metadata(updates)` | Update the run's metadata (progress, phase) that clients read with the run; last write wins, not journaled. |
| `ctx.on_query(name, fn)` | Answers `client.query(run_id, name, args)` with `fn(args)` while this attempt runs (on the worker's query thread); nothing is recorded. See [queries](../../docs/execution-primitives.md#queries). |
| `ctx.score(key, name, value, comment=None)` | [Scores this run's result](../../docs/execution-primitives.md#run-scores) once; `client.score_run(id, score_id, name, value)` and `client.score_summary(workflow=..., worker_build=..., name=...)` from outside |
| `ctx.receive(key, timeout_ms)` | Takes the next message sent to the run (`client.send_message(run_id, message_id, value)`, or `client.message_with_start(key, workflow, version, input, message_id, value)` to [start the key's run](../../docs/execution-primitives.md#message-with-start) if none is active), in order and once: `{"message_id", "sequence", "value", "sent_at_unix_ms"}`. Pauses until one arrives, or returns `None` after `timeout_ms`; with 0 it never waits. |
| `ctx.wait_any(key, {"reply": {"message": True}, "ok": {"signal": "approved"}, "paid": {"event": "order.paid", "match": [...]}}, timeout_ms)` | The first of up to 8 signals, messages or events: `(name, value)`, or `("timeout", None)` ([first of several](../../docs/execution-primitives.md#waiting-for-the-first-of-several-things)). |
| `ctx.wait_for_event(key, event_type, timeout_ms, match=[...])` | Pauses until the next published event of that type whose payload matches every condition (at most 8, such as `{"path": ["total"], "gte": 500}`; see [conditions](../../docs/execution-primitives.md#conditions)); returns `(True, {"id", "type", "payload"})` or `(False, None)`. |
| `loom_worker.definitions.Workflow(name, version)` | Build the workflow-v1 definition in code and `save(dir)` it for the host or dev server ([definitions in code](../../docs/authoring.md#definitions-in-code)). |
| `replay(client, run_id, step_id, handler)` | Replay a recorded step against the handler's current code, with no effects ([checking a change](../../docs/worker-versioning.md#checking-a-change-against-recorded-runs)). |
| `ctx.step(key, effect, fn, retry={"max_attempts": n, ...})` | Runs the call again after it raises, by its own policy, without failing the attempt. Waits at least as long as a provider's `Retry-After` asks ([per-call retries](../../docs/execution-primitives.md#per-call-retries)). |
| `ctx.step(key, effect, fn, output_schema=schema)` | Checks the call's completed result against a schema; a mismatch is recorded as the call's failure ([output validation](../../docs/execution-primitives.md#output-validation)). |
| `ctx.ask(key, question, answer_schema=None, timeout_ms=...)` | Ask a person and wait for the answer: `(answered, answer)` ([asking a person](../../docs/execution-primitives.md#asking-a-person-from-agent-code)). |
| `ctx.patched(change_id)` | Whether this step runs code patched under `change_id`: False for a run that went past that point on older code ([changing code in flight](../../docs/worker-versioning.md#changing-code-while-runs-are-in-flight)). |
| `ctx.spawn(key, name, input, detached=False)` | Starts a child run of a definition declared in the step's `spawn`; returns its workflow ID. With `detached=True`, a [detached run](../../docs/execution-primitives.md#runtime-children-and-detached-runs) that outlives this one. |
| `ctx.join(key, spawn_keys)` | Pauses until those children finish; returns `{key: {"status", "workflow_id", "output"}}`. |
| `ctx.emit(channel, data)` | Appends JSON `data` to the run's output stream (progress, tokens); returns its sequence. |
| `ctx.respond(key, value)` | Answers the [request](../../docs/execution-primitives.md#synchronous-requests) that resumed the wait recorded under `key`; requests sent while the step is busy queue for its next wait. |

Callers send a synchronous request to a step waiting in code with
`Client(url, app_token).send_request(run_id, step_id, name, value, request_id=..., timeout_ms=...)`;
it returns the step's response.

Backends follow a run's stream with an application credential:
`for entry in Client(url, app_token).follow(run_id, after=last_seen): ...` yields entries
in order until the run finishes, resuming exactly after `after`.

Keys must be stable and unique within the step: Loom matches them across attempts and
rejects a recorded key reused with a different effect or input (`journal_divergence`).
The first `sleep`, `wait` or `join` call ends the attempt by raising `Yield` (a
`BaseException`, so `except Exception` does not catch it); Loom resumes the step on a
new attempt, which replays the journal up to that point. Code before a pause runs
again, so put anything with effects inside `ctx.step`.

## How the worker reports outcomes

| Handler result | Reported as |
| --- | --- |
| A JSON value, or `Result(output, receipt_ref=...)` | `completed` |
| `raise Failed(output, retryable=False, retry_after_ms=...)` | `failed` |
| `ctx.sleep` / `ctx.wait` / `ctx.join` pausing | `yielded` |
| Any other exception | `uncertain` with reason `executor_failed` |

For a journaled operation, an unexpected exception or a dead worker process is treated
as a lost worker. If every unfinished entry is `read_only`, `idempotent_mutation` or
(by default) `billable`, Loom starts a new attempt (at once for an exception, after
the lease for a killed process: 30 s by default, configurable per operation with `lease_ms`): completed calls are not repeated, and an
interrupted model call runs again within the next attempt's budget admission. An
unfinished `uncertain_mutation` call is never run again on its own (see below), and a
`billable` one suspends the run if the host registered `recovery: %{billable: :suspend}`.

A one-argument step function receives the entry's idempotency key, the same on every
attempt: pass it to APIs that deduplicate (`lambda key: stripe.charge(..., idempotency_key=key)`)
and declare the step `idempotent_mutation`, so a lost worker never charges twice.

An uncertain call a lost attempt left open is settled by the step's check:
`ctx.step("send", "uncertain_mutation", send, reconcile=lambda key: {"completed": found} if (found := mail.find(id)) else None)`.
It returns `{"completed": result}`, `{"failed": result}`, `{"not_started": True}` (the
call runs now) or None. If nothing can tell, the call is recorded as uncertain and
`step` raises `EffectUncertain` (a `StepError` with `result` `{"reason":
"outcome_unknown", "idempotency_key": ...}`) now and on every later attempt: catch it
to decide, or leave it to fail the step. `journaled_tools` and `JournaledMCPServer`
return it to the model as a tool result instead, so the agent knows the action may
have happened. The host can register `recovery: %{on_unresolved: :suspend}` to
suspend the run for a person (payments) or `%{on_unresolved: :fail}` to fail the step.

The worker renews each claimed attempt's lease every 10 seconds and sets
`ctx.cancelled` when Loom requests cancellation or renewal fails; long handlers should
check it between steps. A request whose reply is lost is retried with the same body,
because every worker route replays exactly. While the lease holds, the worker keeps
trying to reach a server that is restarting, so a call that finished meanwhile is recorded.

### Controlling runs

`Client(url, token)` is also the application's run client:

```python
from loom_worker import Client

loom = Client("http://localhost:4000", "app")
run = loom.submit("order-42", "research", "1", {"topic": "pricing"}, tags=["customer:acme"])
loom.signal(run, "review", "approved", {"by": "ana"}, "approve-42")
done = loom.wait_for(run, timeout=300)
```

| Method | Does |
| --- | --- |
| `submit(command_id, workflow, version, input, host_run_id=None, **options)`, `submit_many(runs)` | Start runs; options `priority`, `tags`, `session`, `ttl_ms`, `idempotency_window_ms`, `start_at_unix_ms` or `delay_ms` |
| `get_run(id)`, `list_runs(where=None, **filters)`, `wait_for(id, statuses, timeout)` | Read runs; `wait_for` returns once the run finishes (or reaches `statuses`) |
| `events(id, after_sequence, limit, types)`, `journal(id, step_id)`, `follow(id)` | A run's events, a journaled step's entries, its output stream |
| `signal(id, step_id, signal_name, value, command_id)`, `cancel(id, command_id, reason)`, `resume(id, command_id)` | Without `expected_revision` they act on the run's current revision, read again if the run moved on meanwhile |
| `replay(id, command_id, input=...)`, `rewind(id, step_id, command_id, step_inputs=...)`, `fork(...)` | Run it again, whole or from a step; `fork` also from a run that is still active ([forking](../../docs/execution-primitives.md#forking-a-run-that-is-still-active)) |
| `answer(id, step_id, answer, command_id, key=None)` | [Answer a question](../../docs/execution-primitives.md#asking-a-person-from-agent-code) a step asked |
| `reschedule_timer(id, step_id, reason, command_id, wake_at_unix_ms=None, delay_ms=None)` | [Move a sleeping or waiting step's timer](../../docs/execution-primitives.md#moving-a-steps-timer) |
| `set_breakpoints(id, [{"step_id": s, "key_prefix": p}], command_id)` | [Where the run pauses by itself](../../docs/execution-primitives.md#breakpoints); `submit(..., breakpoints=[...])` sets them from the start |
| `resolve_step(id, step_id, outcome, reason, command_id, output=None)` | [Complete or skip a stuck step](../../docs/execution-primitives.md#completing-or-skipping-a-stuck-step) |
| `send_message`, `message_with_start`, `query`, `send_request`, `update_metadata` | Talk to a running run |
| `create_read_token(id)`, `complete_waitpoint(token, value)`, `publish_event(event_id, type, payload)` | Browser tokens, waitpoints, events |
| `create_schedule`, `schedules`, `schedule`, `set_schedule`, `trigger_schedule`, `backfill_schedule`, `schedule_history`, `schedule_result`, `scheduled_runs` | [Schedules](../../docs/scheduling.md) (new ones start paused) |
| `create_event_trigger`, `event_triggers`, `event_trigger`, `set_event_trigger` | Runs started by published events, with filters and batching |

`client.pause(run_id, command_id, reason)` and `client.unpause(...)` [pause a run](../../docs/execution-primitives.md#pausing-a-run): no new attempt starts and a running step stops at its next `ctx.step`; unpausing resumes it without repeating recorded calls.

`client.bulk_select(command_id, operation, selection, reason, limit=..., step_id=..., value=...)`
[acts on the runs a search selects](../../docs/execution-primitives.md#bulk-actions-on-a-search):
`operation` is `cancel`, `pause`, `unpause`, `resume`, `retry`, `rewind` or `message`, and
`selection` takes the list filters (`status`, `name`, `tag`, `search`, `where`, the creation
time range). `client.bulk_preview(operation, selection)` counts what it would act on first,
and `client.bulk_result(command_id)` reads a batch's per-run results.

### Payload encryption

`codec=AesGcmCodec(keys, current)` on `Worker` and `PushHandler` (and `Client` for
`send_message` and `follow`) encrypts what goes to Loom and decrypts what comes back;
it needs `pip install "loom-worker[encryption]"`. See
[payload encryption](../../docs/payload-encryption.md).
`OffloadingCodec(FileBlobStore(dir), inner=...)` keeps values over 16 KiB in your
storage and sends Loom a reference, so payloads of any size fit
([large payloads](../../docs/payload-encryption.md#large-payloads)).

### Worker versioning

`build_id="v42"` on `Worker` reports this deployment's build. Runs pinned to a
build are claimed only by its workers; see
[worker versioning](../../docs/worker-versioning.md).

### Lifecycle hooks

`hooks=Hooks(...)` (on `Worker` and `PushHandler`) runs code around every attempt:

```python
from loom_worker import Hooks

def traced(ctx, next):
    with tracer.start_as_current_span(ctx.attempt_id):
        return next()

worker = Worker(client, handlers, hooks=Hooks(
    middleware=[traced], on_start=lambda ctx: db.connect(),
    on_failure=lambda ctx, completion: alert(completion["output"]),
    on_complete=lambda ctx, completion: db.release()))
```

`on_success(ctx, output)`, `on_failure(ctx, completion)` and `on_wait(ctx, completion)`
are also available. Hooks run per attempt: a step that pauses resumes on a new
attempt that starts with `on_start` again. `on_start` and middleware fail the attempt
like the handler when they raise; errors in the later hooks are logged only.
`on_failure` reports a failed or uncertain attempt, which may still be retried; a
definition's `on_failure` handler covers a run that finally fails.

## Serve push invocations

Instead of running a `Worker`, an HTTP function can receive attempts: the Loom host
registers it as a [push endpoint](../loom_server/README.md#push-endpoints) and
invokes it once per attempt with the same handlers. `PushHandler` verifies the
Standard Webhooks signature (rejecting stale requests), runs the handler with a
context whose journal calls go back to Loom with the invocation's attempt token,
and answers with the completion:

```python
from loom_worker import PushHandler

push = PushHandler(os.environ["LOOM_PUSH_SECRET"], {("agent.research", "1"): research})
app.mount("/api/loom", push.asgi)        # FastAPI/Starlette; push.wsgi for Flask/Django
def handler(event, context):             # or an AWS Lambda function URL
    return push.lambda_handler(event, context)
```

`push.handle(method, headers, body)` returns `(status, headers, body)` for any other
server. Before each new step, if less than `reserve_ms` is left before the invocation
deadline (default 10 % of it, at least 5 s), the step pauses instead of starting and
Loom invokes the function again with the journal so far (`auto_yield=False` turns
this off). `ctx.remaining_ms` reports the time left. Pass a list of secrets while
rotating. See the [platform guide](../../docs/push-endpoints.md).

## OpenAI Agents SDK

`loom_worker.openai_agents` makes an [OpenAI Agents SDK](https://openai.github.io/openai-agents-python/)
run durable inside a handler (`pip install "./packages/loom_python[openai-agents]"`).
Each model response, function tool result and MCP tool result is a journaled step,
so after a lost worker, a wait or a push invocation running out of time, the next
attempt runs the agent again and gets recorded results back instead of calling (and
paying for) them twice:

```python
from agents import Agent, RunConfig, Runner
from loom_worker.openai_agents import JournaledMCPServer, JournaledModelProvider, journaled_tools

def support(ctx):
    agent = Agent(
        name="support", instructions="Answer order questions.", model="gpt-5",
        tools=journaled_tools(ctx, [lookup_order, issue_refund], effects={"lookup_order": "read_only"}),
        mcp_servers=[JournaledMCPServer(ctx, crm_server)],
    )
    result = Runner.run_sync(agent, ctx.workflow_input["question"],
                             run_config=RunConfig(model_provider=JournaledModelProvider(ctx)))
    return {"answer": result.final_output}
```

- `JournaledModelProvider(ctx, provider=None)` journals every model the run resolves
  by name, handoff targets included (`MultiProvider` by default); wrap a model object
  with `JournaledModel(ctx, model)`. Calls are keyed `model/<n>` in call order and
  recorded as `billable`; their journal input is a digest of model, instructions,
  input and tools, so changed code fails with `journal_divergence` rather than
  reusing an unrelated answer. Streamed runs stream live on the first attempt; a
  replay yields the recorded `response.completed` event.
- `journaled_tools(ctx, tools, effect="uncertain_mutation", effects={}, reconcile={})`
  journals function tools under `tool/<name>/<call_id>`; the call ID comes from the
  recorded model response. `reconcile[name](arguments_json, idempotency_key)` settles
  a call a lost attempt left open. Hosted tools run inside the model call.
- `approval={"issue_refund": True, "send_email": lambda args: ...}` on `journaled_tools`
  asks a person before those tools run; the step pauses on the question and the
  tool runs once with the approved (or edited) arguments, or the model gets
  `{"loom_outcome": "rejected", ...}` (`on_rejected` replaces it). The SDK's own
  `needs_approval` is turned off for them ([approving tool calls](../../docs/execution-primitives.md#approving-tool-calls)).
- `JournaledMCPServer(ctx, server, effect=..., effects={}, approval={...})` journals MCP tool calls
  under `mcp/<server>/<call_id>`. MCP annotations are hints, so mark read-only tools
  in `effects` yourself. `approval` asks a person before MCP tools run, as for
  `journaled_tools`; the server's own `require_approval` is turned off for those tools.

- `rate_limits=[RateLimit(limiter, units=1, limit_key=None, wait_ms=10000, settle=None)]`
  on `JournaledModelProvider` or `JournaledModel` makes every model call take units
  from [shared rate limiters](../../docs/execution-primitives.md#shared-rate-limits)
  first, such as `RateLimit("openai-tpm", units=estimate_tokens, settle="tokens")`:
  `units` and `limit_key` may be functions of the call (`instructions`, `input`,
  `max_tokens`), and `settle="tokens"` corrects the take by the response's total
  tokens. A long wait pauses the step without holding the worker; grants are
  journaled with the call, so a replay takes none.
- `cache_ttl_ms=` on `JournaledModelProvider` or `JournaledModel` reuses a response
  another run in the same scope recorded for the same model, instructions, input and
  tools ([cross-run cache](../../docs/execution-primitives.md#cross-run-cache));
  `ctx.step(..., cache={"ttl_ms": ms})` does the same for any read-only or billable
  call.
- `ctx.get_memory(key, store, k)`, `ctx.put_memory(key, store, k, value,
  expected_revision=r, ttl_ms=...)`, `ctx.list_memory(key, store, prefix=...)`, `ctx.delete_memory` and `ctx.update_memory(key, store, k, fn)`
  read and write [durable memory](../../docs/execution-primitives.md#durable-memory): keyed JSON state per scope that outlives runs, read and
  written once per entry. `client.get_memory`/`list_memory`/`put_memory`/`delete_memory` use it
  from outside a run.
- `circuit_breaker="openai"` on `JournaledModelProvider` or `JournaledModel` guards
  every model call with the instance's [circuit
  breaker](../../docs/execution-primitives.md#circuit-breakers): while it is open,
  calls wait (or pause the step) instead of failing. `ctx.step(...,
  circuit_breaker=name, wait_ms=ms)` does the same for any call.

`ctx.step_async` is the same journal step for any asyncio code. Run concurrent model
calls with distinct `prefix` values. Each recorded value is at most 64 KiB of JSON.
For a multi-turn session, receive each user turn with `ctx.receive` and pass the
conversation to the next run (`result.to_input_list()`).

## Test

`loom_worker.testing.TestEnv` runs a workflow against a local [dev
server](../../docs/getting-started.md#local-development-server) with your handlers,
in the test process: time is skipped while the run waits on time alone, calls can
be mocked by key, and the run is returned when it finishes or waits for someone
([test kit](../../docs/testing-failures.md#testing-workers-with-the-test-kit)):

```python
run = TestEnv().run("research", "1", {"topic": "loom"}, {("agent.research", "1"): research},
                    mocks={"search": {"hits": 3}})
assert run.status == "completed" and run.ran["search"] == 0
```

Against a dev server (`mix loom.serve --skip-time`), workflows that sleep or back
off finish at once; `client.advance_time(ms)` and `client.skip_time()` move its
virtual clock by hand.

```sh
python3 scripts/check_python_worker.py
```

Set `LOOM_OPENAI_AGENTS_DIR` to a `pip install --target` directory with `openai-agents`
to include the adapter tests, which are skipped otherwise.

The runner starts an in-memory Loom host from `packages/loom_server/scripts/python_worker_host.exs`
and runs `tests/` against it, including a demo that kills a worker process after three
journaled calls and checks that a second worker finishes the run without repeating them.
Unit tests alone: `python3 -m unittest discover -s packages/loom_python/tests -p "test_unit.py"`.
