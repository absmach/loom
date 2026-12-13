# Execution primitives: loops, waits, children, fan-out, usage and fencing

These infrastructure contracts are available through the native engine, Elixir SDK
and authenticated service. Hosts register immutable definitions and operations;
applications submit a registered name/version. Schema 11 requires an explicit host
migration before starting the new runtime. Dedicated agent CLI/MCP, scaffolding
and authoring evaluations remain a later workstream.

## Bounded workflow composition

```elixir
child = %{base_definition | steps: []}
  |> Loom.Workflow.loop("repair",
    %{operation: "generate", operation_version: "1", input: %{}},
    %{operation: "verify", operation_version: "1", input: %{}},
    max_iterations: 4, max_no_progress: 2)

parent = %{base_definition | steps: []}
  |> Loom.Workflow.child("candidate", child, %{"request" => "example"})
  |> Loom.Workflow.wait("review", "reviewed", 60_000, ["candidate"])
  |> Loom.Workflow.gate("approve", "product-approval-v1", dependencies: ["review"])
```

`base_definition` supplies explicit definition/policy versions and finite limits.
Each verifier returns a normal correlated result with a host-verifiable receipt and
`progress: %{candidate_digest: digest, progress_digest: digest,
decision: :repair | :satisfied}`. Digests are lowercase SHA-256 hex. Products attest
what verification means. Missing evidence, exhausted iterations and repeated
candidates cannot publish a result. Every actual generate/verify dispatch uses the
existing attempt, reservation and recovery machinery. Satisfied tails are skipped
without another effect or charge. The original submission is retained unchanged;
lowering version 1 and the finite expanded graph are durable.

Limits: 1–32 iterations, 256 expanded steps per workflow, and at most 1,024 steps,
64 children and depth 8 across a submitted child tree. Definitions containing loops
or children additionally bound the expanded payload to 256 KiB and 4,096 traversal
nodes. The existing plain-DAG public payload bounds remain unchanged. These are
bounded declared trees, with no arbitrary runtime graph mutation. Child leaf outputs
join under their step names; the join fails if it exceeds the parent's output limit
or 4 KiB. Child steps create no wrapper attempt or duplicate charge.

A child has a deterministic submission identity, the parent's scope and a deadline
no later than its parent's. Descendant reservations count against every ancestor's
original spending/token ceiling. Parent cancellation waits for observed child
termination; unknown effects suspend the join. A descendant keeps acting while every
ancestor is running or suspended for inspection, so a suspended child is recovered
inside itself first (inspect, then retry or resume the child) while its parent waits;
the host then resumes the parent, which joins the child's output. A cancelling or
terminal ancestor, or a passed ancestor deadline, stops descendant execution and
budget admission; an attempt refused for that reason ends `cancelled` with reason
`parent_stopped`, never `failed`, so a cancelled parent's children end cancelled. A suspended run cannot itself be cancelled (`incomplete_operation`); settle its uncertain
effects first (inspection that finds an attempt safe to repeat settles it too, even
when another failed step means it will never be retried, and so does a step that
already failed with its attempt left uncertain, such as a journaled call lost while
the run was stopping). A child step counts as settled once its child run has
ended, even if the parent still shows that step `uncertain` (a parent stopping
because its child suspended leaves it so). A remote attempt cancelled before any
worker started it carries Loom's not-started proof (`loom:not-started:<attempt>`):
it has no effect to settle, so it blocks neither resume nor cancel, and resume
runs its step again. Existing diagnostic child links are
separate and do not retroactively create a budget tree. Opt-in remote reattachment
covers compatible loops, waits and child steps. Local effects retain the existing
explicit reconciliation rules.

## Runtime children and detached runs

A journaled step can start runs while it executes: `Loom.Journal.spawn(options, key,
name, input)` (`ctx.spawn` in JavaScript and Python, `c.Spawn` in Go) starts a child of
a definition the step declares in `spawn: %{definitions: [%{name, definition}],
max_children: n}`, and `join` waits for children without holding a worker. A child
shares the parent's scope, deadline and budget, and is cancelled with it.

A run waiting on other runs (a `child` or `map` step, `join`, a `wait_any` with child
branches, a service call) is woken as soon as one of them finishes, fails, is
cancelled or suspends. Between wake-ups it checks them on a backing-off schedule,
from 100 ms up to once a second, so thousands of waiting parents put almost no
load on the store.

A **detached run** is started the same way with `detached: true` (`ctx.spawn(key,
name, input, { detached: true })`, `ctx.spawn(..., detached=True)`,
`c.SpawnDetached`), for work that must happen even if the step's run is cancelled
or fails: a cleanup, a notification, a long follow-up job.

```elixir
{:ok, %{workflow_id: id}} =
  Loom.Journal.spawn(options, "index", "reindex", %{"doc" => doc_id}, detached: true)
```

- It is a top-level run: its own deadline and budget from its definition's limits,
  the scope's current worker build, no nesting depth, and it is not cancelled when
  the run that started it is cancelled or fails.
- It reports `started_by` (`{workflow_id, step_id, key}`) and keeps the starting
  run's scope, actor, priority, tags and session.
- Its definition must be declared in the step's `spawn`, and it counts toward
  `max_children`. It cannot be joined (`join_unknown_child`).
- The spawn is a journal entry: a later attempt gets the same run instead of
  starting a second one, and `detached` is part of the entry, so changing it under
  the same key is a `journal_divergence`.
- It needs `child_start` (the resource has `detached: true`) and `submit` authority.

## Waitpoint tokens

A journaled step can wait for an external system or a person that holds no Loom
credential: it creates a token for one of its signal names, hands over the token's
URL, then waits for that signal.

```js
const { url } = await ctx.createWaitpoint("link", "approved");   // Elixir: Loom.Journal.create_waitpoint/3
await sendEmail({ approveUrl: url });
const { signalled, value } = await ctx.wait("approval", "approved", 86_400_000);
```

`POST /v1/waitpoints/:token` with `{"value": ...}` (`Loom.complete_waitpoint/3`,
`Loom.Client.complete_waitpoint/3`) delivers the value as that signal, as the run's
own context; no bearer credential is read. A token completes at most once; an
unknown token is 404, and completing before the step waits returns
`signal_not_waiting` (retry), unless the request gives `wait_ms`: then it is held
until the step waits, as a [signal](#named-signals) is. Later attempts get the same token back from the
journal. The token is the authority: keep it secret, send it only over TLS, and put
a page of your own in front of any link a person clicks, since mail scanners
prefetch links (the route accepts POST only).

## Run inbox: messages for agent sessions

A signal reaches only a step that is already waiting for it. Long-running agents
and chat sessions need input that can arrive at any time: the next user turn, a
steering instruction, a correction. Send it to the run's inbox. A message is
accepted whether or not the run waits for it; it queues until a journaled step
receives it, in send order, exactly once.

```js
// The agent: one turn per message, until the user leaves.
for (let turn = 1; ; turn++) {
  const msg = await ctx.receive(`msg-${turn}`, { timeoutMs: 3_600_000 });  // Elixir: Loom.Journal.receive_message/3
  if (msg === null || msg.value.text === "/bye") break;
  const reply = await ctx.step(`answer-${turn}`, "billable", msg.value, () => model(msg.value));
  await ctx.emit("chat", reply);                       // the run stream carries replies
  const steer = await ctx.receive(`steer-${turn}`, { timeoutMs: 0 });  // never waits
  // ... use steer?.value before the next model call
}

// The application: send each turn; a resend of the same message_id is harmless.
await client.sendMessage(runId, { message_id: turnId, value: { text } });
```

`POST /v1/runs/:run/messages` with `{"message_id", "value"}` (`Loom.send_message/3`,
`Loom.Client.send_message/3`, JavaScript `client.sendMessage`, Python
`client.send_message`) needs `signal` authority and returns the message's
`sequence`. A receive returns `{message_id, sequence, value, sent_at_unix_ms}` at
once if a message is queued; otherwise the step waits without holding a worker and
resumes when one arrives, or returns null (Elixir `:timeout`) after `timeout_ms`.
With `timeout_ms` 0 it never waits and returns null (Elixir `:empty`). The received
message is recorded in the journal, so replay returns the same one; use a new key
for each receive.

Limits: a message is at most 64 KiB of JSON and a run takes at most 1,000 messages
(`inbox_full`); a finished run refuses them (`workflow_not_active`). The same
`message_id` with a different value is `idempotency_conflict`. The first step that
receives owns the run's inbox; another step's receive fails with `inbox_in_use`.
Each wait counts toward a step's 64 yields, so continue as new (`ctx.continueAsNew`)
every few dozen turns for open-ended sessions. Replies go out through the run's
[output stream](../packages/loom_server/API.md); approvals use signals or
[waitpoint tokens](#waitpoint-tokens).

### Message-with-start

When a conversation, ticket or user should have one live session, send each message
with a `key` instead of a run ID. Loom delivers it to the active run started under
that key, or starts that run first (Temporal's signal-with-start, on the inbox):

```js
await client.messageWithStart({ key: `ticket-${id}`, workflow: "support", version: "1",
  host_run_id: `ticket-${id}`, input: { ticket: id }, message_id: eventId, value: { text } });
// → { workflow_id, generation, started, sequence }
```

`POST /v1/runs/message-with-start` takes the submit body without `command_id`, plus
`key`, `message_id` and `value` (`Loom.message_with_start/3`, Python
`client.message_with_start`). The key's runs are generations: when the current run
has finished, the next message starts generation + 1. Concurrent first messages
reach one run, because each generation is submitted under a command ID derived
from the scope, key and generation. Starting needs `submit` authority and messaging
`signal` authority; a retried call with the same `message_id` is not queued twice.

## Rewind from a step

Rewind runs a finished run again from one step, for example after fixing the bug
that failed it. The chosen step and every step after it run again; every other step
that completed or was skipped keeps its recorded output and does not execute, so its
model calls, charges and other effects are not repeated. The result is a new run
(the original and its history are unchanged) that reports `rewound_from` and marks
each reused step `reused: true`:

```js
const { workflow_id, reused_steps, rerun_steps } =
  await client.rewind(failedRunId, { command_id: "rewind-42", step_id: "summarize" });
```

Python `client.rewind(run_id, step_id, command_id)`, Elixir `Loom.rewind/3`, and
`POST /v1/runs/:run/rewind` do the same.

- **What is reused:** a step outside the rewound part depends only on steps that are
  also outside it, so its recorded output is exactly what it would compute again.
  Steps that run again receive those outputs as their dependencies.
- **Gates ask again** when any step after them runs again: an approval covers the
  work it was given for, not a second execution of it.
- **Steps that did not finish** (failed, cancelled, never started) outside the
  rewound part run again. Loom never finishes a run while an effect is unsettled, so
  a rewind cannot repeat an uncertain effect unseen; a suspended run must be
  reconciled first (`run_not_finished`).
- **Loops** rewind as one step: rewinding (or forking) from a loop, or from any of its
  iterations' steps as snapshots list them (`@loop/<id>/<n>/generate`), runs all its
  iterations again.
- **Recorded calls are reused** inside the journaled steps that run again
  (`journal: "reuse"`, the default). Each starts with a copy of the original's
  completed calls, sleeps and waits: a call made again with the same key and input
  returns its recorded result without running (reported `reused`), so a fix late in
  an agent step does not pay for its earlier model calls again. A call whose input
  changed runs fresh instead of being a `journal_divergence`, and so do calls that
  failed. Tokens, spawns, continue-as-new and responses are not copied; they belong
  to the original run. Copied entries show `rewound_from` in the step's journal.
  `journal: "fresh"` copies nothing, for example to get a new answer from a model
  call whose input did not change.
- **Corrected step inputs:** when the failure was a bad step input rather than a
  bug, pass `step_inputs`, a list of up to 32 `{step_id, input}` for operation,
  service, child or map steps. The new run's definition gives each of those steps
  the corrected `input`, and each runs again with every step after it, even outside
  the part `step_id` starts. Its recorded calls whose input did not change are still
  reused. `rewound_from.corrected_inputs` names the corrected steps:

  ```js
  await client.rewind(failedRunId, { command_id: "rewind-43", step_id: "search",
    step_inputs: [{ step_id: "search", input: { query: "invoices 2026" } }] });
  ```

  Python takes `step_inputs={"search": {...}}`. A step without an input
  (`step_input_not_supported`) or not in the definition (`unknown_step`) is refused.
- The new run keeps the run input, priority, tags and session, and takes the scope's
  current worker build, so a fixed worker runs the rewound steps.
- It needs read access to the original and submit authority. The same `command_id`
  returns the same run; reusing it with another step is an `idempotency_conflict`.

Replay runs the whole definition again, optionally with a new input; rewind keeps
the run input (correcting step inputs if asked) and reuses everything before the
chosen step.

### Forking a run that is still active

A fork is a rewind of a run that has not finished: an agent tries another path
from a checkpoint while the original keeps going, for example a second answer from
the same research with a different prompt:

```js
const { workflow_id } = await client.fork(runId, { command_id: "try-2", step_id: "draft",
  step_inputs: [{ step_id: "draft", input: { style: "short" } }] });
```

`POST /v1/runs/:run/fork` takes rewind's body (`Loom.fork/3`, `Loom.Client.fork/3`,
Python `client.fork`, Go `Fork`; or rewind with `allow_active: true`). Everything
above applies, plus:

- **Only finished work is reused.** A step outside the forked part is reused once it
  completed or was skipped. One that is running when you fork refuses the fork
  (`step_still_running`, 409, naming the steps), so its work is never started a
  second time unseen; fork again once it finishes, or fork from that step to run it
  in both runs.
- **Both runs go on.** Steps in the forked part run in the original and in the fork,
  each with its own attempts, effects and limits. Each new `command_id` makes another
  fork of the same run.
- **The journal is copied as of the fork.** A journaled step that runs again in the
  fork reuses the calls the original had recorded when the fork was made
  (`rewound_from.forked_at_unix_ms`), not those it records later, so an agent forked
  mid-session keeps its earlier model calls without paying for them again. A wait
  that was still open is waited for again in the fork.
- A suspended or cancelling run cannot be forked (`run_not_finished`); reconcile it
  first.

## Synchronous requests

A request asks a running step something and returns its answer in the same call
(Temporal's workflow updates). The step waits in code for a name and responds under
the wait's key:

```js
// In the step: answer each question; work between them as usual.
for (let turn = 1; ; turn++) {
  const { signalled, value } = await ctx.wait(`q-${turn}`, "question", 3_600_000,
    { schema: { type: "object", required: ["text"] } });       // Python ctx.wait, Go c.Wait
  if (!signalled) break;
  const answer = await ctx.step(`answer-${turn}`, "billable", value, () => model(value.text));
  await ctx.respond(`q-${turn}`, answer);                        // Python ctx.respond, Go c.Respond
}

// The application: waits for the answer.
const answer = await client.sendRequest(runId,
  { requestId: turnId, stepId: "agent", name: "question", value: { text }, timeoutMs: 30_000 });
```

`POST /v1/runs/:run/requests` with `{"request_id", "step_id", "name", "value",
"timeout_ms"}` (1–60,000; `Loom.send_request/3`, Python `client.send_request`, Go
`SendRequest`) needs `request` and `signal` authority and returns `{"response"}`. The
request is recorded before it is delivered, so retrying a `request_id` after a lost
reply or a timeout returns the same response; the same ID with another value is
`idempotency_conflict`.

A step that is not waiting for the name when the request arrives (it is in a model
call, sleeping, or waiting for something else) gets it queued. Requests queue in
arrival order, up to 32 per step (`request_queue_full`), and each is delivered at the
step's next wait for its name while the caller keeps waiting, so a caller never has
to time its request to the agent's loop. Errors:

- `signal_schema_mismatch` (422): the wait's schema refuses the value; the step keeps
  waiting for a valid one.
- `request_not_accepted` (409): the step or run finished before the request was
  delivered, or the name is reserved (`loom:` and `event:` names).
- `request_timeout` (504): no answer within `timeout_ms`. The request stays delivered
  or queued; retry the same `request_id` to keep waiting.
- `workflow_finished_without_response` (422): the run finished after delivery without
  a `respond` for that wait.

Use requests when the caller needs the answer. Use the [inbox](#run-inbox-messages-for-agent-sessions)
for input that needs no reply, and [queries](#queries) to read state without
changing the run.

## Queries

A query reads live state from the code of a running step, by name, without
changing the run (Temporal's workflow queries). The step registers handlers; a
caller asks; the worker holding the attempt answers:

```js
// In the step: answer from in-memory state while the agent works.
ctx.onQuery("progress", () => ({ stage, toolsCalled, tokens }));   // Python ctx.on_query, Go c.OnQuery

// The application:
const progress = await client.query(runId, "progress", null, { timeoutMs: 2000 });
```

`POST /v1/runs/:run/queries` with `{"name", "args"?, "timeout_ms"?}` (100–30,000,
default 5,000; `Loom.query/6`, Python `client.query`) needs `request` authority and
returns `{"result"}`. Nothing is journaled: a query never changes the run, and
asking twice runs the handler twice. Errors:

- `query_unavailable` (409): no step of the run is running on a remote worker. A
  paused, queued or finished run has no code to ask; read its
  [metadata](#run-metadata), stream or projection instead.
- `unknown_query` (404): the step registered no handler with that name.
- `query_failed` (422): the handler raised.
- `query_timeout` (504): no answer in time. Workers that do not poll for queries
  (push functions, Elixir workers, older SDKs) let queries time out.

A worker long-polls `POST /v1/worker/queries` for its running attempts only after
a step registers a handler, and answers with `POST /v1/worker/query_answer`. A run
holds at most 32 unanswered queries (`query_limit_reached`). Handlers run on the
worker's query loop, concurrently with the step, so read shared state safely.

Use queries for state that only the running code has, such as an agent's current
plan or progress. Use metadata for state that should outlive the attempt.

## Run metadata

A run carries a small mutable JSON object that its steps and the application update
while it works: the current phase, progress, counts a UI shows. Clients read it as
`metadata` in the run (`GET /v1/runs/:run`).

```js
await ctx.setMetadata("phase", "indexing");                       // JS; Python ctx.set_metadata, Go c.SetMetadata
await ctx.updateMetadata([{ op: "set", key: "progress", value: 0.4 }, { op: "delete", key: "error" }]);
await client.updateMetadata(runId, [{ op: "set", key: "priority_note", value: "VIP" }]);  // the application
```

Embedded Elixir operations use `Loom.RunMetadata.set/3` and `update/2`; the
application uses `Loom.update_metadata/3` or `POST /v1/runs/:run/metadata` with
`{"updates": [...]}` (`signal` authority). Updates apply in order, atomically.

Metadata is state, not history: the last write wins and nothing is journaled, so a
step that runs again (after a pause or a lost worker) writes again. Keep results in
step outputs and the journal; use metadata for what a person watching the run wants
to see now. A run holds at most 64 keys of at most 128 bytes and 64 KiB in all
(`metadata_limit_reached`); a finished run refuses updates (`workflow_not_active`).

### Searching runs by metadata and input

Metadata doubles as search attributes (Temporal's search attributes). Run listing
and counts take `where`: up to 8 [conditions](#conditions) that must all match,
each on a path rooted at `metadata` or `input`:

```js
await ctx.setMetadata("stage", "needs_review");   // in the step
const page = await client.listRuns({
  status: "running",
  where: [
    { path: ["metadata", "stage"], equals: "needs_review" },
    { path: ["input", "customer", "tier"], in: ["gold", "platinum"] },
    { path: ["metadata", "confidence"], lt: 0.6 },
  ],
});
```

Python `client.list_runs(where=[...], status="running")`, Elixir
`Loom.list(i, ctx, where: [%{path: ["metadata", "stage"], equals: "needs_review"}])`
and `Loom.aggregate/3`, and HTTP `GET /v1/runs?where=<JSON array>` (also
`/v1/run-aggregates`) do the same. A metadata update is searchable at once, so an
agent can publish its state ("waiting on legal", a confidence score, the tool it is
stuck on) and an operator or another agent finds every run in that state. Paths
rooted elsewhere fail with `invalid_search_path`.

Conditions apply with the other filters before paging, over the same bounded
creation-range scan (`scan_limit`, default 10,000). Values encrypted by a
[payload codec](payload-encryption.md) cannot match; put what should be searchable
in metadata in plain form.

## Run scores

An agent's run can complete and still be wrong. Scores say how good a result was,
so you can compare workflows and worker builds and roll back a build whose
answers got worse. A step scores its own run, and evaluators or people score any
run from outside, also once it finished:

```js
await ctx.score("self-check", "quality", grade, { comment: "cited 3 sources" });
await client.scoreRun(runId, { score_id: "eval-17", name: "quality", value: 0.4, comment: "missed the refund" });
const { scores } = await client.scoreSummary({ workflow: "support", name: "quality" });
```

`score`/`score_run`/`score_summary` in Python, `Score`/`ScoreRun`/`ScoreSummary` in
Go, `Loom.Journal.score/5`, `Loom.score_run/3` and `Loom.score_summary/3` in
Elixir; `POST /v1/runs/:id/scores` and `GET /v1/scores` over HTTP; **Score run** on
the dashboard, whose run page lists a run's scores.

- **A score** has a `name` (`quality`, `thumbs`, `tool_errors`), a number `value`
  (any scale; keep one per name), an optional `comment` (1 KiB) and its `source`:
  the step that scored, or the actor. A step's score is recorded once, like a
  journaled call; from outside, `score_id` deduplicates (the same content returns
  the same score, other content `idempotency_conflict`). A run keeps at most 64
  (`score_limit_reached`) and lists them as `scores`.
- **Summaries:** every score also updates, in the same commit, its scope's
  aggregate for the run's workflow, [worker build](worker-versioning.md) and score
  name: `count`, `average`, `min`, `max`, `last_at_unix_ms`. Narrow
  `score_summary` by `workflow`, `worker_build` or `name` to compare builds.
- **Rollout:** a [build ramp](worker-versioning.md#rolling-out-a-build-gradually)
  can roll back on scores: `rollback.score` `{name, min_scores, below}` ends the
  ramp once its runs have that many scores of that name averaging below `below`.
- **Authority:** policy actions `score_run` and `observe_scores`.

## Output validation

Model output is often almost right. Loom checks it against a schema, in the same
JSON Schema subset as a definition's `input_schema`, so a malformed answer is
retried instead of flowing into the next step.

- **Operation steps:** `output_schema` on the step
  (`Loom.Workflow.operation(d, "extract", "llm.extract", "1", output_schema: schema,
  retry: %{max_attempts: 3, initial_delay_ms: 1000})`, or `"output_schema"` in a JSON
  definition). A completed attempt whose output does not satisfy it fails instead,
  retryably, with output `{"reason": "output_schema_mismatch", "path", "error"}`;
  the step's `retry` policy runs it again, and without one the step fails with that
  output. The attempt's usage and receipt are kept: the work was done and paid for.
  The schema is checked when the definition is submitted (`invalid_input`, path
  `steps.N.output_schema`).
- **Journaled calls:** the `output_schema` option of a call (`output_schema:` in
  `Loom.Journal.step/6`, `outputSchema` in JavaScript, `output_schema=` in Python,
  `StepOptions.OutputSchema` in Go). Loom checks a completed result when it is
  recorded; one that does not satisfy the schema is recorded as the call's failure,
  and the call returns a step error with `{"reason": "output_schema_mismatch",
  "path", "error", "output"}`. The code decides: ask again under another key
  (`answer#2`), or fail the step. A later attempt of the step runs a refused call
  again instead of replaying the refusal. An invalid schema is refused before the
  call runs (`invalid_output_schema`).

The check sees what is recorded, so it cannot inspect results that
[payload encryption](payload-encryption.md) encrypts before they reach Loom.

## Per-call retries

A step's `retry` policy reruns the whole step. Inside a journaled step, one flaky
call (a model API that times out, a rate-limited search) can have its own policy,
so it runs again without failing the attempt, repeating nothing else and using
none of the step's attempts:

```python
answer = ctx.step("search", "read_only", lambda: search(query),
                  retry={"max_attempts": 5, "initial_delay_ms": 500, "backoff_factor": 2,
                         "max_delay_ms": 30_000})
```

`retry: %{...}` in `Loom.Journal.step/6`, `{ retry: { maxAttempts, initialDelayMs,
backoffFactor, maxDelayMs } }` in JavaScript and `StepOptions{Retry: &RetryPolicy{...}}`
in Go do the same.

- **Policy:** the fields and bounds of a step's `retry`: `max_attempts` (2–100 tries
  in all), `initial_delay_ms` (default 1,000), `backoff_factor` (1–10, default 2)
  and `max_delay_ms` (default 60,000). The delay before try n+1 is
  `initial_delay_ms × backoff_factor^(n-1)`, at most `max_delay_ms`.
- **What is retried:** an exception (an error in Go) raised by the call. A
  `StepFailure` (`{:error, _}` in Elixir) is the code's own answer and is recorded
  at once. The SDK reports the error's type and message, which the journal keeps
  as the call's `last_error`, with `tries` so far and, while it waits, `retry_at_unix_ms`.
- **"Try again in N seconds":** when the provider says how long to wait, as with a
  rate limit, Loom waits that long or the policy's delay, whichever is longer (at most
  24 hours; `max_delay_ms` does not shorten it). In Python and JavaScript this works on
  its own for an error that carries its HTTP response: the SDK reads `Retry-After`.
  Otherwise raise `Failed` with `retry_after_ms` (`retryAfterMs`) inside the call,
  return `&loom.Failed{RetryAfter: loom.RetryAfter(resp.Header)}` in Go, or raise
  `Loom.Journal.RetryAfter` in Elixir. A worker lost during the wait does not shorten
  it: its replacement waits out the rest.
- **Where it waits:** delays up to the call's `wait_ms` (default 10 s, at most 60 s)
  are waited in the worker; a longer one pauses the step under `<key>#retry` (status
  `sleeping`) without holding a worker, and a new attempt runs the call when it is
  due. That counts toward a step's 64 yields, not its `max_attempts`; the pause
  survives restarts.
- **When tries run out:** the call is recorded failed with `{"reason":
  "retries_exhausted", "tries", "error"}` and the code gets a step error it can
  handle (fall back to another provider, or fail the step); later attempts replay
  that failure.
- **Not for uncertain mutations:** an exception does not say whether a payment or
  an email went out, so a policy on an `uncertain_mutation` call is refused
  (`invalid_retry_policy`); a [reconcile check](concepts.md#effects-and-uncertainty) settles those.
- **With a circuit breaker:** each failed try counts against the call's breaker.

The dashboard's **Calls** table shows a retried call's failed tries, last error and
next run. On the wire: `retry` and `wait_ms` on `journal_begin`, and
`journal_commit` with outcome `retry`, the error as `result` and an optional
`retry_after_ms` (0–86,400,000; servers before this version refuse it, so upgrade the
server before the workers), which replies
`retry` with `retry_after_ms`, `yield` or `failed`.

## Step timeouts

An operation step's `timeout_ms` (1 ms–24 h) bounds each attempt from dispatch. The
attempt's deadline is the earlier of that and the run's deadline, so remote workers
see it and their leases never outlive it.

| When the timeout passes | Result |
| --- | --- |
| A remote attempt no worker has claimed | `failed` with reason `not_started`: nothing ran, so a step `retry` policy applies |
| A local `read_only` attempt still running | Stopped; `failed` with reason `step_timeout` |
| Any other running attempt | A lost worker: a journaled step is recovered by its next attempt under its recovery policy (an interrupted model call runs again), an uncertain effect nothing settles is returned to the code as `EffectUncertain`, or suspends the run or fails the step per `on_unresolved` |

A replacement attempt counts toward the step's `limits.max_attempts`, not toward
`max_steps`: that bounds the steps of a run, not how often a crash or a `retry` policy
repeats one.

## Shared rate limits

Model providers and APIs limit requests and tokens per minute for a whole account,
not per workflow. A shared rate limiter is a named token bucket that every step
and every journaled call of the instance draws from, so all runs together stay
under the provider's limit.

```elixir
{Loom,
 id: "agents",
 rate_limits: %{
   "openai-rpm" => %{limit: 500, period_ms: 60_000},
   "openai-tpm" => %{limit: 200_000, period_ms: 60_000},
   "per-user" => %{limit: 20, period_ms: 60_000, partition: :tenant}
 },
 ...}
```

A limiter allows `limit` units (1–1,000,000,000) per `period_ms` (1 s–24 h; their
product at most 2^53), refilled continuously, with bursts of at most `limit`. Units are whatever the host
counts: requests, tokens, cents. Each key has its own bucket; with
`partition: :tenant`, so does each application and tenant, so one tenant cannot
use up another's share. At most `max_keys` buckets (default 1,024, at most 4,096)
can be below full at once per limiter; a full bucket is dropped, so idle keys cost
nothing. At most 64 limiters can be configured.

**At dispatch.** An operation step lists up to 8 limits; each attempt takes all of
them together, or none:

```elixir
Loom.Workflow.operation(d, "summarize", "llm.summarize", "1",
  rate_limits: [%{limiter: "openai-rpm"}, %{limiter: "per-user", key: ["user_id"], units: 1}])
```

`key` is a path into the run input (a run without it uses the shared `null`
bucket) and `units` defaults to 1. Until the buckets have the units, the step stays
`ready` with no attempt and is admitted when they will have refilled. Its
projection then shows `rate_limited: %{since_unix_ms, limiters}`, and the run
records one `operation_rate_limited` event. Automatic retries take units again;
an attempt that resumes a step after an in-code sleep or wait does not.
Submission rejects a limiter the instance does not configure
(`unknown_rate_limiter`) and `units` above its `limit` (`units_exceed_limit`). A
limiter removed after submission fails the step (`rate_limiter_not_configured`).

**In journaled code.** Agent steps make many model calls inside one step. Acquire
units just before each one, and settle the real amount afterwards:

```js
const estimate = countTokens(messages) + maxOutputTokens;
await ctx.rateLimit(`tpm-${turn}`, "openai-tpm", { units: estimate, limitKey: account });
const reply = await ctx.step(`model-${turn}`, "billable", () => callModel(messages));
await ctx.settleRateLimit(`tpm-${turn}`, reply.usage.total_tokens);
```

The AI adapters do this for every model call: `journaledModel(ctx, model, {
rateLimit: [{ limiter: "openai-tpm", units: estimateTokens, settle: "tokens" }] })`
for the Vercel AI SDK, and `JournaledModelProvider(ctx, rate_limits=[RateLimit(...)])`
for the OpenAI Agents SDK.

`rateLimit` (`rate_limit` in Python, `RateLimit` in Go, `Loom.Journal.rate_limit/4`
in Elixir) is a journal entry. If the bucket is short, the worker waits up to
`waitMs` (default 10 s, at most 60 s) and asks again; for a longer wait the step
pauses like a sleep without holding the worker, and resumes and asks again once
the units will have refilled. A granted entry is reused by later attempts, so a
replayed step never takes units twice. `settleRateLimit` refunds or charges the
difference between the acquired and the used units, once per acquisition. A
bucket charged beyond its units goes negative (at most one period's worth) and
refills from there. The journal shows each entry's `limiter`, `units`, `granted`
and `settled_units`.

The wire form is `journal_begin` with `kind: "rate_limit"`, `limiter`, optional
`limit_key`, `units` and `wait_ms`. The reply is `completed` with `{units,
remaining}`, `retry` with `retry_after_ms` (within `wait_ms`; nothing is recorded),
or `yield`. Settling is `kind: "rate_limit_settle"` with `acquired_key` and the used
`units`, and replies `{delta}`.

**Sandboxed model calls.** Workloads that call models through Airlock's gateway
take the same buckets: the gateway policy lists `rate_limits` in its admission
grant, and a short bucket refuses the call with a 429 and `retry-after` before
anything is spent. See [gateway accounting](runtime-admission.md#gateway-accounting).
Workers that reserve stable calls themselves pass `rate_limits` (limiter, units,
optional `limit_key`, `settle: "tokens"`) on `reserve_usage`; a short bucket
returns `rate_limited` (HTTP 429, `retry_after_ms`, `Retry-After`).

**Reading limiters.** `Loom.rate_limits/2` (`GET /v1/rate-limits`,
`client.rateLimits()`) lists every limiter with its `active_keys` and its 100
busiest buckets (`key`, `available` units, `full_in_ms`); tenant-partitioned
buckets are listed for the caller's scope only. It requires `:observe_rate_limits`.

**Changing limits at runtime.** When a provider raises your tier, change the
limiter without a restart (`:manage_rate_limits`; HTTP `POST /v1/rate-limits` with
an operator credential):

```elixir
{:ok, %{revision: rev}} = Loom.rate_limits(instance, context)
{:ok, receipt} = Loom.set_rate_limit(instance, context, %{command_id: "tier-3",
  expected_revision: rev, limiter: "openai-tpm", limit: 2_000_000, period_ms: 60_000,
  reason: "Usage tier 3"})
```

One command adds or changes a limiter (`limit`, `period_ms`, optional `partition`,
`max_keys`) or removes it (`remove: true`), under an instance-wide `revision`; an
exact replay returns its receipt (`Loom.rate_limit_result/3`, `GET
/v1/rate-limits/commands/:id`) with `previous` and `current`. Once a change is
stored, the stored limiters replace the `rate_limits:` startup option. A changed
limiter keeps each bucket's available units, capped at the new limit, and steps
waiting at dispatch ask again at once. A removed limiter's buckets are dropped;
new submissions naming it are rejected and waiting steps fail
(`rate_limiter_not_configured`).

Buckets are one storage row per limiter, written under the store's writer lock, so
concurrent acquisitions never exceed a limit, across nodes sharing a PostgreSQL
store too. A provider can still reject a call (another client may share the
account): treat its 429 as a definite failure with `retry_after_ms`.

## Circuit breakers

When a model provider or an API goes down, every run that calls it fails, retries
on its own, and fails again: attempts, budget and the provider's patience are
spent on a dependency that cannot answer. A circuit breaker watches the
dependency's failures across every run of the instance. Once they pass a
threshold it opens, and work that uses it waits instead of failing. After a pause
one probe goes through; its success closes the breaker and everything resumes.

```elixir
{Loom,
 id: "agents",
 circuit_breakers: %{
   "openai" => %{failure_threshold: 5, window_ms: 60_000, open_ms: 30_000, max_open_ms: 600_000},
   "payments" => %{failure_threshold: 3, open_ms: 60_000, when_open: :fail}
 },
 ...}
```

| Option | Default | Meaning |
| --- | --- | --- |
| `failure_threshold` | 5 | Failures (1–1,000) within `window_ms` with no success between them that open the breaker |
| `window_ms` | 60,000 | How far back failures count (1 s–24 h) |
| `open_ms` | 30,000 | How long it stays open before a probe (1 s–24 h) |
| `max_open_ms` | `open_ms` | A failed probe opens it again for twice as long each time, up to this |
| `probes` | 1 | Attempts (1–16) let through at once while half open |
| `probe_timeout_ms` | 60,000 | A probe that never reports frees its slot after this |
| `when_open` | `:wait` | `:fail` fails a step at once with reason `circuit_open` instead of waiting |

At most 64 breakers can be configured.

**On a step.** An operation step names the breaker of the dependency it calls:

```elixir
Loom.Workflow.operation(d, "charge", "shop.charge", "1", circuit_breaker: "payments")
```

While the breaker is open the step stays `ready` with no attempt, so it uses no
attempt, budget or rate-limit units, and is admitted when the breaker half-opens.
Its projection shows `circuit_open: %{since_unix_ms, circuit_breakers}` and the run
records one `operation_circuit_open` event. With `when_open: :fail` the step fails
with reason `circuit_open` instead. A probe belongs to an attempt that runs: a step
that took one and then waits for a rate limit, or is denied admission
(outstanding capacity or budget), gives it back at once. Submission rejects a breaker the instance does
not configure (`unknown_circuit_breaker`).

**On a journaled call.** Agent steps call a provider many times inside one step;
guard each call:

```js
const reply = await ctx.step(`model-${turn}`, "billable", () => callModel(messages),
  { circuitBreaker: "openai" });
```

`circuitBreaker` (`circuit_breaker=` in Python, `StepOptions.CircuitBreaker` in Go,
`circuit_breaker:` on `Loom.Journal.step/6`) is checked only by a call about to
run: a recorded or cached result is returned as usual. While the breaker is open
the worker waits up to `waitMs` (default 10 s, at most 60 s) and asks again; for a
longer wait the step pauses like a sleep under `<key>#circuit` without holding the
worker, and asks again when it resumes. The AI adapters take the same option for
every model call: `journaledModel(ctx, model, { circuitBreaker: "openai" })` and
`JournaledModel(ctx, model, circuit_breaker="openai")`. On the wire,
`journal_begin` carries `circuit_breaker` and `wait_ms`, and replies `retry` with
`retry_after_ms` or `yield` while the call must wait; with `when_open: :fail` it
is refused with `circuit_open` (HTTP 409).

**What counts.** A failure is an attempt that failed definitely without
`retryable: false`, whose code threw (`executor_failed`) or that outlived its step
timeout; for a guarded call, such an attempt ending while the call was open. A
completed attempt, or a guarded call committed as completed, is a success.
Cancellations, lost workers, unresolved effects, attempts never started, capacity
or budget refusals and failures the code recorded for a call (`StepFailure`, or
`{:error, _}` in Elixir) count for neither: they say nothing about the
dependency's health.

**States.** `closed` lets everything through. `open` holds everything until
`open_ms` has passed. `half_open` lets `probes` attempts through: a probe's success
closes the breaker and every waiting step is asked again at once; its failure
opens it again for twice as long (up to `max_open_ms`). With
`notification: %{types: [:circuit_opened, ...]}`, a breaker opening records a
`circuit_opened` notification for the run whose failure opened it, with
`circuit_breaker: %{name, failures, trips, opened_at_unix_ms, retry_at_unix_ms}`;
`Loom.Alerts` sends it to Slack, PagerDuty, webhooks or email like any other.

**Reading and forcing breakers.** `Loom.circuit_breakers/2` (`GET
/v1/circuit-breakers`, `client.circuitBreakers()`, `:observe_circuit_breakers`)
lists each breaker's effective `state`, `automatic_state`, `override`,
`recent_failures`, `probes_in_flight`, `opened_count` and `config`, and while not
closed `opened_at_unix_ms` and `retry_at_unix_ms`. During an incident an operator
can pause a dependency everywhere, or let everything through:

```elixir
{:ok, _} = Loom.set_circuit_breaker(instance, context, %{command_id: "inc-42",
  circuit_breaker: "payments", state: :open, reason: "Provider incident INC-42"})
```

`state` is `:open`, `:closed` or `:auto` (`:manage_circuit_breakers`; HTTP `POST
/v1/circuit-breakers` with an operator credential). Returning a forced-open
breaker to `:auto` lets one probe through before it closes. Waiting steps are asked
again at once. An exact replay returns its receipt (`Loom.circuit_breaker_result/3`,
`GET /v1/circuit-breakers/commands/:id`) with `previous` and `current`.

Each breaker is one storage row, written under the store's writer lock with the
attempt outcome that changes it, so every node sharing a PostgreSQL store sees
one state.

## Cross-run cache

Agents and pipelines often repeat the same expensive call: the same prompt to a
model, the same document to summarize. With `cache`, a step or a journaled call
whose input matches one an earlier run recorded (in the same scope, within its
TTL) gets that result back without running. Only `read_only` and `billable` work
can be cached; skipping it changes nothing but cost. Mutations always run
(`cache_requires_read_only_or_billable`).

**Journaled calls.** Pass `cache` with a TTL (1 s to 30 days):

```js
const answer = await ctx.step(`model-${turn}`, "billable", () => callModel(messages), {
  input: { messages }, cache: { ttlMs: 86_400_000 },
});
```

`cache=` in Python, `StepOptions{Cache: &loom.CacheOptions{TTL: ...}}` in Go and
`cache: %{ttl_ms: ...}` on `Loom.Journal.step/6`. The call's journal input is the
cache key, so a model call with the same model and parameters hits; the AI
adapters take the same option (`journaledModel(ctx, model, { cache: { ttlMs } })`,
`JournaledModelProvider(ctx, cache_ttl_ms=...)`). A hit is recorded in the journal
with `cached_from` (the run, step and key it came from) and replies `cached: true`;
a completed call stores its result for later runs. Calls share a namespace per
operation (`call:<operation>@<version>`) unless they name one (`name`). Use it for
deterministic calls: a sampled model answer is reused as is.

**Steps.** An operation step declares `cache: %{ttl_ms: ..., key: [paths], name: ...}`:

```elixir
Loom.Workflow.operation(d, "summarize", "llm.summarize", "1",
  cache: %{ttl_ms: 7 * 86_400_000, key: [["workflow", "document_id"]]})
```

Without `key`, the cache key is the step's whole input (run input, step input and
dependency outputs); with it, the values at those paths. A cached step completes
at once with the recorded output and no attempt; its projection shows
`cached_from: %{workflow_id, step_id}` and the run records `step_cache_hit`. Only a
step with no attempt yet looks the cache up; retries and resumed pauses run.

Each namespace keeps at most 1,024 live entries per scope, dropping the oldest;
expired entries go when it is next written. `Loom.clear_step_cache(instance,
context, namespace)` (`POST /v1/step-cache/clear`, `:manage_step_cache`) empties a
namespace of the caller's scope, for example after changing a prompt template:
`"call:agent.research@1"` or `"step:llm.summarize@1"`.

## Durable memory

Agents need state that outlives a run: what a user prefers, what an agent learned
about a customer, a counter, a claim on a resource. Durable memory keeps JSON
values per scope in named stores, addressed by key, and lets journaled code read
and write them with the same guarantees as its other calls:

```js
const { value: profile } = await ctx.getMemory("profile", "profiles", userId);
// ... plan with what the agent remembers ...
await ctx.updateMemory("learned", "profiles", userId, (p) => ({ ...p, tone: "brief" }));
```

`get_memory`, `put_memory`, `delete_memory` and `update_memory` in Python,
`GetMemory`, `PutMemory`, `DeleteMemory` and `UpdateMemory` in Go and
`Loom.Journal.get_memory/4` and friends in Elixir. The first argument is the
journal key, as for every journaled call.

- **Read once, write once.** Each call is a journal entry applied in the commit
  that records it. A later attempt of the step (after a crash, a retry or a
  pause) gets the recorded value or write result back: a read does not change
  under replay, and a write is not applied twice.
- **Revisions.** Every write takes the store's next revision, never reused even
  after a delete, so `expectedRevision` is a safe compare-and-set: 0 means the key
  must not exist, N that its revision is still N. In journaled code a mismatch is
  a result, not an error (`{ written: false, revision: current }`), so code can act
  on it deterministically. A read of an absent key answers `revision: 0` and
  `value: null`.
- **`updateMemory`** reads, calls your function and writes with the read
  revision, reading again when another run or the host wrote in between (up to
  `maxTries`, 10). Its entries are `<key>:get:<n>` and `<key>:put:<n>`, so the
  function must be deterministic. Use `putMemory` with `expectedRevision: 0` to
  claim something exactly once across runs.
- **Listing.** `listMemory(key, store, { prefix, after, limit })` (`list_memory`,
  `ListMemory`, `Loom.Journal.list_memory/4`) returns a store's keys starting with
  `prefix`, in key (byte) order, with their values, revisions and expiry: at most
  `limit` (20, up to 100) and 64 KiB of entries per page, recorded like a read.
  A value too large for a page is left out: its entry has `value: null` and
  `value_omitted: true`, and `getMemory` reads it.
  `next` is the cursor to pass as `after` for the next page, or null at the end. Use
  key prefixes as a hierarchy: `user-42/preferences`, `user-42/facts/…`.
- **Expiry.** `putMemory(..., { ttlMs })` (1 s to 10 years) keeps a key until its
  deadline: then it reads as absent, drops out of listings, counts as absent for
  `expectedRevision`, and is deleted by a sweep within about a minute. A write
  without `ttlMs` keeps the key until deleted, so writing a key again renews or
  removes its deadline. Use it for session state and caches of what an agent saw.
- **Rewind and fork.** A rewound or forked run reads and lists memory afresh (it
  may have changed since); a write it repeats unchanged is reused rather than
  applied again.
- **From outside a run.** `GET /v1/memory/:store/:key`, `GET /v1/memory/:store`
  (`prefix`, `after`, `limit` up to 100; a page also stops at about 1 MiB of values),
  `POST /v1/memory/:store/:key` (`value`, optional `expected_revision` and `ttl_ms`;
  a mismatch is `stale_revision`) and `POST /v1/memory/:store/:key/delete`, with
  `read_memory` / `write_memory` authority; `getMemory`/`listMemory`/`putMemory`/
  `deleteMemory` on every client and `Loom.get_memory/4`, `Loom.list_memory/4`,
  `Loom.put_memory/6`, `Loom.delete_memory/5`. A read shows `updated_by`: the run
  and step, or the actor, that wrote last, and `expires_at_unix_ms`.

Values are JSON of at most 64 KiB and go through the payload codec, so they are
encrypted, or offloaded, like run inputs (encrypted values cannot be searched,
but keys and prefixes can). A store holds at most 100,000 keys per scope. Each
scope sees only its own memory, and expiring a retired scope deletes it. Memory
lives in PostgreSQL schema 18 (`memory_entries`). To keep runs of one key from racing at all, give their definition
[flow control](concepts.md#capacity-budgets-and-measurements) keyed on the same
value with `max_running: 1`.

## Sagas: undo completed work

A step that changes the world can declare how to undo it. If the run then ends
failed, cancelled or rejected, Loom undoes every completed step, newest first:

```elixir
Loom.Workflow.new("order", ...)
|> Loom.Workflow.operation("reserve", "stock.reserve", "1",
  compensate: %{operation: "stock.release", operation_version: "1"})
|> Loom.Workflow.operation("charge", "payments.charge", "1", dependencies: ["reserve"],
  compensate: %{operation: "payments.refund", operation_version: "1"})
|> Loom.Workflow.operation("ship", "shipping.create", "1", dependencies: ["charge"])
```

If `ship` fails, Loom refunds the charge, then releases the stock. Code running inside a journaled step can
register an undo with the call it undoes, so an agent that charged a card,
booked a slot or opened a ticket gets those undone when its run fails later:

```elixir
Loom.Journal.step(options, "charge", :idempotent_mutation, %{"amount" => 5}, fn -> charge() end,
  compensate: %{operation: "payments.refund", operation_version: "1", input: %{"amount" => 5}})
```

The same option exists in every SDK: `compensate: { operation, version, input }` in
JavaScript, `compensate={...}` in Python and `StepOptions{Compensate: &loom.Compensation{...}}`
in Go.

- **What is undone.** Every step with `compensate` that completed, and every
  journaled call with `compensate` that completed, even when the step that made
  it failed afterwards. A step or call whose outcome is *uncertain* (the charge may
  have happened) is undone too, with `"status" => "uncertain"` and a null output,
  so the undo must tolerate work that never happened. Failed and skipped work is
  not undone.
- **How.** In the same commit that ends the run, Loom records
  `compensation: %{workflow_id}` on it and the intent to start one compensation
  run. That run is delivered at least once with an identity derived from the run,
  so a crash never loses it and redelivery never starts a second one. The
  compensation run (named `<name>.compensation`, reporting `compensates`) has one
  step per undo, `undo-1-charge`, `undo-2-reserve`, ..., each depending on the one
  before: undo happens strictly in reverse order. An undo that keeps failing stops
  the ones after it, and the compensation run's failure alerts like any other run
  (`run_failed`), so a person can retry it.
  An undo that outstanding capacity or the budget denies does not fail it: the
  compensation run is held (`admission_policy: :suspend`, a `capacity_blocked` or
  `budget_blocked` attention issue) until someone resumes it once there is room,
  so a full limit never drops work that still has to be undone.
- **Retries.** An undo whose registration can retry automatically (`read_only`,
  `idempotent_mutation`, or billable with `automatic_retry`) retries up to 10
  times with backoff by default; `compensate: %{..., retry: %{max_attempts: 20}}`
  overrides. Give undos idempotent registrations.
- **Undo input.** The undo step's input under `"step"` is `%{"workflow_id",
  "step_id", "call" (the journal key, null for a step), "status" ("completed" or
  "uncertain"), "input" (the declared compensate input; for a step, by default its
  own input), "output" (what the step or call returned), "run_input"}`.
- **Rewind.** Rewinding a compensated run runs the undone steps again, with every
  step after them, instead of reusing results whose effects were undone, and never
  copies a compensated journal call.
- **Checks.** Submission refuses an undo whose operation is not registered
  (`unknown_compensation_operation`) or whose `retry` it could never apply; a
  journaled call with a bad `compensate` is refused with `invalid_compensation`.
  Undo declarations inside child, map, spawn and failure-handler definitions are
  checked too; each child run compensates its own work.

Temporal leaves sagas to workflow code (a list of undo functions run in a
`finally`), and Hatchet, Inngest and Trigger.dev have no built-in compensation.
In Loom the undo list is durable state, and the undo run is itself a normal run
with retries, alerts and history.

The [payment demo](../examples/payment_demo/README.md) runs this end to end: a
worker is killed right after charging, the card is still charged once, and the
charge is refunded when shipping fails.

## Failure handlers

A definition's `on_failure` is a definition whose run Loom starts when a run of it
fails, for compensation, refunds, cleanup or alerts:

```elixir
order = Loom.Workflow.new("order", ..., on_failure: refund_definition)
  |> Loom.Workflow.operation("charge", "shop.charge", "1")
```

The handler run's input is `%{"failed_run" => %{"workflow_id", "name", "host_run_id",
"input", "failed_steps" => [%{"step_id", "output"}], "completed_steps" => [%{"step_id",
"output"}]}}`, and its projection reports
`handles_failure_of`. The intent to start it commits with the failure itself and is
delivered at least once by the notification service, with an identity derived from
the failed run, so a crash never loses it and redelivery never starts a second
handler. It starts as the failed run's owner under current submit authority, whether
or not the host configured notifications. A handler denied by the budget or a
capacity limit is suspended for an operator to resume, not failed, unless its
definition sets `admission_policy`. Handlers cannot declare their own
`on_failure`; cancelled and suspended runs do not start one. To undo each completed
step in reverse order, declare [sagas](#sagas-undo-completed-work) instead.

## Service calls across teams

A child step runs a definition in the caller's own scope. A **service step**
runs a workflow another team owns and exposes, in that team's scope and under
that team's authority, the way Temporal Nexus connects namespaces. The caller
depends on a name and a contract, not on the other team's code, credentials or
runs.

The instance exposes services by name:

```elixir
{Loom, id: "platform", services: %{
  "billing.charge" => %{
    scope: %{application: "billing", resource: "payments", tenant: :caller},
    actor: %{id: "svc-billing", authority_ref: "billing-runner"},
    definition: BillingWorkflows.charge()}}, ...}
```

`tenant: :caller` runs each call in the caller's tenant; a string fixes it. A
caller's step names the service and chooses exactly what input crosses over:

```elixir
Loom.Workflow.service(order, "pay", "billing.charge",
  dependencies: ["quote"],
  input: %{"currency" => "EUR"},
  input_from: %{"amount" => ["dependencies", "quote", "amount"],
                "customer" => ["workflow", "customer_id"]})
```

When the step is ready, the host is asked `call_service` for the caller (with
the step and service name), so it decides which teams may call which services.
The call is then planned once, with an identity derived from the caller run and
step, and submitted as the service's actor, which needs `submit` like any
submission. The callee has its own deadline, limits, budget and flow control, and
records `called_by` (caller workflow, step, scope and service). The step waits,
then completes with `%{"service_workflow_id", "output"}` (the callee's final
outputs, at most 16 KiB), fails when the callee fails or is rejected
(`service_failed`, `service_rejected`), and is uncertain when the callee suspends.
A caller that is cancelled or fails cancels the call, as the service's actor.

The caller cannot read the callee run (`not_found` in its scope); the service's
own scope can. Submission rejects a step naming a service the instance does not
expose (`unknown_service`); the host's denial fails the step
(`service_forbidden`).

## HTTP requests

A step can make one HTTP request to a destination the host allows, without a
worker: `Loom.HTTP` is a built-in operation. The host registers each destination
with its base URL, the methods and paths it may call, and its credentials; a
definition, or an agent writing one, names the destination and the request, and
can reach nothing else.

```elixir
{Loom, operations: %{
  {"http.billing", "1"} => Loom.HTTP.operation(
    base_url: "https://billing.example.com",
    allow: [{"POST", "/v1/charges"}, {"GET", "/v1/charges/*"}],
    headers: %{"authorization" => {:env, "BILLING_TOKEN", "Bearer "}},
    idempotency_header: "Idempotency-Key")}, ...}

order
|> Loom.Workflow.http("charge", "http.billing",
  method: "POST", path: "/v1/charges", body: %{"currency" => "EUR"},
  from: %{"body.amount" => ["dependencies", "quote", "amount"]},
  dependencies: ["quote"], retry: %{max_attempts: 5, initial_delay_ms: 1000})
```

In a JSON definition the step is an operation step whose `input` is the request:
`{"kind": "operation", "operation": "http.billing", "operation_version": "1",
"input": {"method": "POST", "path": "/v1/charges", "body": {...}}}`. The
development server registers destinations from `operations.json`
(`{"http.billing@1": {"http": {"base_url": ..., "allow": [["POST", "/v1/charges"]], ...}}}`).

- **Request:** `method`, `path` with `{name}` placeholders filled from `params`
  (each value is one encoded segment), `query`, `headers`, and a JSON `body` or a
  form-encoded `form`. `from` copies values from the step's input (the run input,
  dependency outputs) into `body.k`, `form.k`, `query.k`, `params.k` or
  `headers.k`.
- **Allowlist:** a request whose method and path match no `allow` entry, a path
  with `..` or a query in it, or a header the host sets (credentials, the
  idempotency header, `host`) is refused without being sent. Redirects are not
  followed. `*` in an allowed path matches one segment, a final `**` the rest.
  Plain `http` needs a loopback host or `allow_http: true`; `https` verifies the
  certificate and host name (`ssl:` adds options such as a private CA).
- **Secrets:** host headers are read when the request is sent (a value, `{:env,
  var}`, `{:env, var, prefix}` or a function) and never stored in the run, its
  events or attempts. An unset variable fails the step (`secret_unavailable`)
  without sending.
- **Idempotency:** with `idempotency_header`, every request but `GET` and `HEAD`
  carries the step's key, the same on every attempt of that step of that run
  (`Loom.HTTP.idempotency_key/1`), so a provider that deduplicates by it performs a
  retried request once. A rewind or replay is another run with another key.
- **Outcome:** 2xx (or a status in `accept`, such as `[404]`) completes the step
  with `{"status", "headers", "body"}`: a JSON body decoded, text as is, anything
  else as `body_base64`; only the host's `response_headers` are kept. Other
  statuses fail it with the same output. 408, 425, 429, 5xx and connections that
  failed before sending are retryable by the step's `retry` policy, after any
  `Retry-After` seconds; other failures are final. Each attempt sends exactly one
  request.
- **Lost responses:** a timeout, closed connection or malformed response after
  sending is retried when the destination is `read_only` or deduplicates
  (`idempotent_mutation`, the default with an idempotency header). Otherwise
  (`uncertain_mutation`, the default for a destination that may change things
  without a key) it, a 500, 502 or 504, and a response over `max_response_bytes`
  (default 64 KiB) make the outcome uncertain: the run is suspended for a
  person to settle instead of sending the request twice.
- The entry is an ordinary operation registration, so `rate_limit:`,
  `circuit_breaker:` and the other registry options can be merged into it, and
  step `timeout_ms`, `run_if`, caching and `compensate` apply.

## Fan-out over a list

A `map` step starts one child run of a declared definition per item of a list and
joins them in item order, without worker code:

```elixir
parent = %{base_definition | steps: []}
  |> Loom.Workflow.operation("search", "docs.search", "1")
  |> Loom.Workflow.map("summaries", summarize, {"search", ["documents"]},
    max_items: 20, dependencies: ["search"], input: %{"style" => "brief"})
```

`over` names a direct dependency and a key path into its output; the value must be a
list of at most `max_items` (1–64) items, or the step fails with `map_over_not_list`
or `map_too_many_items` and starts no child. Each child's input is the step's
`input` object with `"item"` and `"index"` added. Every child command is planned in
one transaction before any child is submitted, with an identity derived from the
parent, step and index, so a lost reply never starts a second child for an item.

The step completes with `{"items": [{"status", "workflow_id", "output"}, ...]}`
(each `output` is that child's leaf outputs, as for a child step) and fails with
`output_limit_exceeded` if this exceeds the parent's output limit. Under
`on_item_failure: fail` (the default), the first failed or cancelled child stops
the step: unstarted items are never submitted, running ones are cancelled, and the
step fails with `map_item_failed` or `map_item_cancelled`, naming the `index` and
`child_workflow_id`, once all have stopped. Under `continue` every child runs to the
end and its status is reported per item. A suspended child suspends the step, as
for a child step. A map step counts as `max_items` children against the child-tree
limits above. Children run under their own definition's flow control, so a
`max_running` there bounds how many items run at once.

## Parallel calls in code

Inside a journaled step, an agent often needs many independent calls at once:
search ten sources, embed fifty chunks, call several tools. `map` runs a function
over a list as journaled calls, a bounded number at a time:

```python
pages = ctx.map("fetch", urls, lambda url: fetch(url), effect="read_only", concurrency=5,
                retry={"max_attempts": 3})
```

`await ctx.map(key, items, fn, { concurrency })` in JavaScript, `loom.Map(c, key,
effect, items, fn, loom.MapOptions{Concurrency: 5})` in Go and
`Loom.Journal.map(options, key, effect, items, fun, concurrency: 5)` in Elixir.

- **Journaled per item:** each item is its own call under `<key>/<index>`, with the
  item as its recorded input, and any step option (`retry`, `output_schema`,
  `cache`, ...) applies to each. A later attempt replays finished items and runs
  only the rest; a changed list is a journal divergence, not a silent mix.
- **Bounded:** at most `concurrency` calls run at once (1–64, default 8); up to 256
  items. Results come back in item order.
- **Failures:** once the running calls finish, the first failure by index is raised
  (a step error the code can handle); a call that ends the attempt (a long retry
  backoff, a paused run) ends it first, so the step never finishes while one of its
  calls is still waiting to resume.
- **Partial results:** `settle=True` (`{ settle: true }`, `MapSettled` /
  `ParallelSettled` in Go, `settle: true` in Elixir) returns every item's outcome
  instead (`{"ok": true, "value"}` or `{"ok": false, "error"}` for a recorded
  failure), for example to summarize the pages that loaded and skip the one that did
  not. An exception the journal did not record still fails the attempt, since a
  later attempt could answer differently.
- **Stopping early:** `fail_fast=True` (`failFast`, `MapOptions.FailFast`) starts no
  new call after a failure, to save paid work that a final failure makes pointless.
  Calls already running finish and are recorded; with `settle`, items never started
  are `{"ok": false, "skipped": true}`. Which items started depends on timing.
- **Different calls at once:** `parallel({"search": fn, "weather": fn})` (`Parallel`
  in Go) runs calls by key and returns results by key.
- **Child runs:** `fan_out(key, name, inputs)` (`fanOut`, `FanOut`) starts one child
  run of a definition declared in the step's `spawn` per input and waits for all of
  them without holding the worker, returning each child's status and output in
  order (at most 64, and the step's `max_children`).

## Named signals

`Loom.Client.signal(client, run_id, command)` sends `POST /v1/runs/{id}/signals`:

```elixir
%{"command_id" => "review-123", "expected_revision" => snapshot["revision"],
  "step_id" => "review", "signal_name" => "reviewed", "value" => %{"approved" => true}}
```

Native `Loom.signal/3` also includes `schema_version: 1` and `workflow_id`.
Signals require current native `:signal` authority. The wait commits an absolute
deadline when entered (timeout 1 ms–1 year, clamped to the workflow deadline).
Restart cannot renew it. Payload, task completion, event and command receipt commit
together. Exact replay returns the original reply; conflicting replay, wrong names,
late signals and stale revisions are rejected. Signals are single-consumption waits;
evidence-bound approval decisions still use gates.

A signal that comes before its step waits (a person clicks "approve" a moment before
the step reaches its wait) can be held until the step does: `wait_ms` (0–60000)
keeps the request open, and Loom delivers it to the step's first wait for that
signal, then answers. The JS, Python and Go clients send `wait_ms` 10000 unless told
otherwise. The revision it names may be older than the run's by then, but only while
no wait of that step for that signal has closed since; journaled code that waits for
the same signal more than once can name the wait with `wait_key` (its journal key).

A refusal says whether trying again can help, and carries the run's `run_status` and
`revision` and the step's `step_status`, so the sender need not read the run:

| Code | Means | Try again? |
| --- | --- | --- |
| `signal_not_waiting` (422) | The step has not reached its wait (yet), or `wait_ms` passed first | Yes, later or with `wait_ms` |
| `wait_closed` (409) | The step finished, or the wait `wait_key` names is over | No |
| `workflow_not_active` (422) | The run is not active: `run_status` says whether it ended or is suspended | Only once a suspended run resumes |
| `wait_expired` (422) | The wait timed out | No |
| `unknown_step`, `unknown_signal` (422) | No such step, or no step waits for this signal | No |
| `stale_revision` (409) | The run changed since the revision read | Read it again |

### Signal and message schemas

A wait can declare what it accepts, so a malformed signal is refused at the API
(`signal_schema_mismatch`, 422) and the step keeps waiting, instead of waking code
that then fails on the value:

- **Wait steps:** `"signal_schema"` on a definition's wait step
  (`Loom.Workflow.wait(d, "review", "reviewed", timeout, [], signal_schema: schema)`).
- **Waits in code:** `ctx.wait(key, name, timeout_ms, schema=...)` in Python,
  `ctx.wait(key, name, timeoutMs, { schema })` in JavaScript, `c.Wait(key, name,
  timeout, loom.WaitOptions{Schema: ...})` in Go and `Loom.Journal.wait(options, key,
  name, timeout_ms, schema: ...)` in Elixir record the schema with the wait.
- **The run's inbox:** a definition's top-level `"message_schema"` checks every
  message sent to the run (`Loom.send_message/3`, message-with-start, bulk
  messages): one that does not satisfy it is refused with `message_schema_mismatch`.

Schemas use the `input_schema` subset of JSON Schema and are checked when declared:
an invalid one fails the definition (`invalid_input` at its path) or the wait in
code (`invalid_signal_schema`).

## Waiting for the first of several things

An agent often waits for whichever comes first: the user's reply, an approval, a
payment, or ten minutes passing. `waitAny` waits for all of them at once in one
journal entry, without holding a worker:

```js
const { name, value } = await ctx.waitAny("turn", {
  reply: { message: true },
  approved: { signal: "approved", schema: { type: "object", required: ["by"] } },
  paid: { event: "payment.succeeded", match: [{ path: ["order"], equals: orderId }] },
}, { timeoutMs: 600_000 });
if (name === "timeout") { /* nothing came */ }
```

`wait_any(key, branches, timeout_ms)` returns `(name, value)` in Python,
`c.WaitAny(key, timeout, loom.Branch{...}...)` a `Fired` in Go and
`Loom.Journal.wait_any/4` `{:ok, name, value}` or `:timeout` in Elixir.

- **Branches:** up to 8, each named. A **signal** (with an optional schema; a
  signal that does not satisfy it is refused with `signal_schema_mismatch`), the
  run's next **message** (one branch at most; its value is the message as
  `receive` returns it) or an **event** of a type whose payload matches a filter
  (its value is the event as `waitForEvent` returns it), or a **child** run this
  step started with `spawn` under a key (`{ child: "research" }`) finishing, with
  `{ status, workflow_id, output }` as a join gives (a key this step did not spawn
  is `join_unknown_child`). Each signal name and event type appears once; `timeout`
  is reserved. Anything else is `invalid_wait_branches`.
- **First wins:** the step resumes with `{ name, value }` for the first that came,
  or `{ name: "timeout", value: null }`. A message already queued, or a child
  already finished, when the wait begins wins at once. The other branches stop listening: later signals for them
  are refused and their events start nothing.
- **Durable:** the answer is recorded, so a later attempt of the step gets the same
  branch back, and the wait survives a restart: a message or event that arrives
  while the instance restarts is taken when the step is reattached.
- **Operators:** the step waits as `waiting_signal` with `yield.signal_name`
  `loom:any`; [move its timer](#moving-a-steps-timer) or
  [complete it](#completing-or-skipping-a-stuck-step) like any wait.

A child that loses keeps running; cancel it, or join it later.

## Wait timeouts, sleeps and conditional steps

By default a wait that passes its timeout fails its step and the run. Declare
`on_timeout: :continue` to complete it instead with output `%{"timed_out" => true}`.
A `sleep` step pauses for `duration_ms` (1 ms–1 year) without a worker, attempt or
capacity. Its absolute wake time commits when it starts sleeping, clamped to the
workflow deadline; it completes with `%{"woke_at_unix_ms" => ms}`.

`run_if` on an operation, gate, wait, sleep, child or map step tests one **direct
dependency's** output at a key path with one [condition](#conditions). When it is
false the step becomes `skipped`: no effect, attempt or charge, and a
`step_skipped` event. Dependents treat `skipped` like
`completed` with `null` output, so branches can rejoin:

```elixir
base
|> Loom.Workflow.wait("review", "reviewed", 86_400_000, [], on_timeout: :continue)
|> Loom.Workflow.operation("escalate", "notify.manager", "1", dependencies: ["review"],
  run_if: Loom.Workflow.run_if("review", ["timed_out"], true))
|> Loom.Workflow.operation("publish", "docs.publish", "1", dependencies: ["review"],
  run_if: Loom.Workflow.run_if("review", ["timed_out"], true, negate: true))
|> Loom.Workflow.sleep("cool-down", 60_000, dependencies: ["escalate", "publish"])
```

Equality is exact (`3` does not equal `3.0`). A dependency that was itself skipped
has no output, so every path is missing. Keys are object keys only. A signal value is the wait's output, so avoid a `timed_out`
key in signal payloads you branch on. Conditions cannot be declared on loop steps.
Restart follows the normal recovery mode: reattachment re-arms the recorded wake
or timeout time; otherwise the run suspends for explicit continuation, which keeps
completed and skipped steps.

## Conditions

`run_if`, event-trigger `filter`s, waits for events in code (`waitForEvent`
`match`), `cancel_on` `filter`s and [run search](#searching-runs-by-metadata-and-input)
`where` share one condition language. A condition is a
`path` of object keys and exactly one operator:

| Operator | Matches when the value at `path` |
| --- | --- |
| `equals`, `not_equals` | is (is not) exactly the JSON value |
| `in`, `not_in` | is (is not) one of 1–32 JSON values |
| `gt`, `gte`, `lt`, `lte` | compares with a number (numbers) or a string (strings, in byte order, so ISO 8601 times sort correctly); other types never match |
| `exists` | is present (`true`) or missing (`false`); JSON `null` is present |
| `contains` | is an array holding that element, or a string holding that substring |
| `starts_with` | is a string with that prefix |

A missing path matches only `not_equals`, `not_in` and `exists: false`. Lists of
conditions (at most 8) must all match; use `in` where you would write "or" over
one path.

### Groups: or across fields

Where a list of conditions is accepted, an element can also be a group:
`{"any_of": [...]}` matches when any of its 1–8 members does, `{"all_of": [...]}`
when all do. Members are conditions or groups, nesting up to 4 levels with at most
32 conditions in all (`group_too_deep`, `too_many_conditions`), so a router can say
"refund or chargeback, or anything the classifier is unsure about":

```json
"run_if": {"step": "classify", "any_of": [
  {"path": ["intent"], "in": ["refund", "chargeback"]},
  {"all_of": [{"path": ["confidence"], "lt": 0.6}, {"path": ["amount"], "gte": 100}]}]}
```

`run_if` takes a group beside its `step` in place of a path and operator. The SDKs
build groups with `Loom.EventTrigger.any_of/1` and `all_of/1` (and
`Loom.Workflow.run_if/2`), JavaScript `{ anyOf: [...] }` / `{ allOf: [...] }`, Go
`loom.AnyOf(...)` / `loom.AllOf(...)`, and Python and HTTP the snake-case keys.

```elixir
Loom.EventTrigger.filter(["total"], 500, op: :gte)
Loom.EventTrigger.filter(["region"], ["eu", "uk"], op: :in)
Loom.Workflow.run_if("score", ["value"], 0.8, op: :gte)
```

JavaScript takes the camel-case names (`notIn`, `startsWith`), Python and HTTP
the snake-case ones, and Go `loom.Where(path, "gte", 500)`. `cancel_on` entries
combine `match` (event paths equal to paths of the run's input) with `filter`
(conditions on the event alone):

```elixir
cancel_on: [%{event_type: "subscription.changed",
  match: [%{event: ["user_id"], input: ["user_id"]}],
  filter: [Loom.EventTrigger.filter(["status"], ["cancelled", "refunded"], op: :in)]}]
```

## Pausing a run

`Loom.pause/3` (`POST /v1/runs/:id/pause`, `client.pause` in every SDK) stops one
active run without losing anything it has done, for an operator to look at a
misbehaving agent; `Loom.unpause/3` (`/unpause`) lets it go on.

```elixir
Loom.pause(i, context, %{schema_version: 1, command_id: "p1", workflow_id: run, reason: "looping on search"})
Loom.unpause(i, context, %{schema_version: 1, command_id: "u1", workflow_id: run, reason: "fixed the tool"})
```

While a run is paused:

- No new attempt starts. Steps that become ready (after a dependency, a sleep, a
  signal or a retry delay) wait; an attempt queued for a worker slot keeps its
  place.
- A running journaled step stops at its next call or `spawn`: the call does not
  run, the attempt ends and frees its worker, and the step waits. A call that
  already began records its result; recorded results are still returned.
- A step that is not journaled finishes its current attempt.
- Remote attempts no worker has claimed are withdrawn: discovery, the run's
  pending list and push endpoints no longer offer them, and a claim is refused
  with `run_paused` (their `remote.state` reads `paused`). A worker that claimed
  one before the pause cannot start it (`run_paused`); once its lease lapses the
  attempt is withdrawn too. On unpause the same attempts are offered again and
  waiting workers are woken. A worker that already started runs on, and its
  report is taken.
- The run reports status `paused` (also as a list filter) and `pause` with the
  `reason`, `actor_id` and `paused_at_unix_ms`; `workflow_paused` and
  `workflow_unpaused` are in its events. It can still be cancelled.

On unpause, each stopped step resumes on a new attempt that reuses its recorded
calls and makes the call it stopped at, and held steps start. Pausing survives a
restart. `expected_revision` is optional on both commands. Pausing a paused run is
refused with `run_paused`, unpausing a running one with `run_not_paused`; policy
actions `pause` and `unpause`. The signal name `loom:unpause` is reserved for the
engine.

### Breakpoints

A breakpoint pauses a run by itself where you want to look: before a step starts,
or before an agent's next call to a tool. Give them with the submission, or set
them on a live run:

```elixir
Loom.Workflow.submission(d, id, id, input,
  breakpoints: [%{step_id: "publish"}, %{step_id: "agent", key_prefix: "tool/refund/"}])

Loom.set_breakpoints(i, context, %{command_id: "bp-1", workflow_id: run,
  breakpoints: [%{step_id: "agent", key_prefix: "tool/"}]})
```

`breakpoints` on `POST /v1/runs` (and `submit` in every client), and
`POST /v1/runs/:id/breakpoints` (`setBreakpoints`, `set_breakpoints`,
`SetBreakpoints`) to replace them; `[]` clears them.

- **`step_id` alone** pauses the run before that operation step starts an attempt.
- **With `key_prefix`** it pauses the run when journaled code in that step begins a
  call or `spawn` whose journal key starts with it, such as an AI adapter's
  `tool/refund/<call_id>`. The step stops at that call as at any pause: earlier
  calls are recorded, this one has not run.
- **A hit** is the run's pause: status `paused`, `pause.breakpoint` with the step
  (and `key`), `actor_id` `loom`, event `workflow_breakpoint_hit`. It uses the
  breakpoint up, so **unpause** goes on from there (making the call it stopped at)
  until the next one; set it again to stop there again. Inspect the run, answer or
  signal it, or [rewind](#rewind-from-a-step) it with a corrected input instead.
- **Limits:** at most 16 per run, each naming a step of the run (`unknown_step`
  otherwise when set on a live run); the run reports those left as `breakpoints`.
  Hits survive restarts like any pause. Policy action `set_breakpoints`.

## Completing or skipping a stuck step

A step can wait for something that will never come: a lost approval message, a
signal nobody will send, a sleep set far too long, children that cannot finish.
`Loom.resolve_step/3` (`POST /v1/runs/:id/resolve-step`, `resolve_step` in the
clients, **Complete or skip step** on the dashboard) lets an operator settle it so
the run goes on:

```elixir
Loom.resolve_step(i, context, %{command_id: "unstick-1", workflow_id: run,
  step_id: "approval", outcome: :completed, output: %{"approved" => true},
  reason: "approved by phone"})
```

- **Which steps:** one that waits with no attempt running: a wait step, a sleep, a
  join on children, or a journaled step that yielded at one of them, in an active
  or paused run (a paused run's next steps wait for the unpause). Anything else is
  `step_not_resolvable`: a running step, one not ready yet, a gate (decide it
  instead), a child or service step, a finished one.
- **Outcome:** `completed` records `output` (JSON, within `max_output_bytes`) as
  the step's output, which its dependents receive; `skipped` settles it with a null
  output, as a `run_if` skip does. A yielded journaled step ends there; it does not
  run again.
- **Record:** the step's history has `resolved` (outcome, actor, reason, time) and
  the run's events `workflow_step_resolved`. The reason is required.
- **Authority:** policy action `resolve_step`: it replaces the step's own evidence
  with an operator's, so grant it like other operator commands. `expected_revision`
  is optional; the same command ID returns the same receipt.
- **An effect nothing can see:** in a **suspended** run, a step whose latest attempt
  is `uncertain` and that no inspection settled (a remote worker gone for good after
  it started, an effect neither the worker nor the operation's `inspect/2` can
  check) can be resolved as `completed` (with `output`) or `failed`. The operator
  answers for that statement: it is recorded as a definite inspection result would
  be, with the receipt `loom:resolved:<command_id>`, so the run can then be
  resumed, retried or cancelled. `failed` is accepted only here; `skipped` is not.
- **After the run ended:** a run can end with an attempt still `uncertain` (it
  was cancelled once its other attempts were settled, or it failed). That attempt
  still holds its outstanding-operation slot. Resolving its step as `completed` or
  `failed` settles its latest uncertain attempt alone and releases the slot; the
  run and its steps stay as they ended. With nothing uncertain left the answer is
  `workflow_not_active`. Inspection (`reconcile`) and `cancel_effect` are accepted
  for such an attempt too.

## Moving a step's timer

A sleep set too long, a review that needs another day, a backoff you want to skip
while testing a fix: `Loom.reschedule_timer/3` (`POST /v1/runs/:id/reschedule`,
`reschedule_timer` in the clients, **Move timer** on the dashboard) moves the timer of a step that is sleeping or
waiting, without completing it:

```elixir
Loom.reschedule_timer(i, context, %{command_id: "wake-1", workflow_id: run,
  step_id: "cool-down", delay_ms: 0, reason: "skip the cool-down"})
```

- **Which timers:** a sleep step's wake time and a wait step's timeout, and for a
  journaled step that yielded, its sleep, wait, question (`ask`), `receive` or
  event wait timeout, or the wait for a rate limit, circuit breaker or retry
  backoff. Anything else is `step_not_waiting`.
- **When:** `wake_at_unix_ms`, or `delay_ms` from now (0: now), clamped to between
  now and the run's deadline; the reply's `deadline_unix_ms` is the time set. Earlier
  or later both work, any number of times: the timer the step had keeps no claim.
- **What happens then:** what would have happened at the old time. A sleep wakes
  (a sleep step completes with `woke_at_unix_ms`, a journaled step resumes past
  its sleep, a rate-limited one asks for its units again); a wait times out, and
  fails or continues as its `on_timeout` says. To decide its outcome instead,
  [complete or skip the step](#completing-or-skipping-a-stuck-step) or send the
  signal.
- **Record:** the step's projection shows the new `sleep_deadline_unix_ms`,
  `wait_deadline_unix_ms` or `yield.deadline_unix_ms`; its history has
  `rescheduled` (time, previous time, actor, reason) and the run's events
  `workflow_timer_rescheduled`. The new time survives a restart of the instance.
- **Authority:** policy action `reschedule_timer`; the reason is required,
  `expected_revision` is optional and the same command ID returns the same receipt.

## Asking a person from agent code

An agent that needs a decision mid-step asks for it in code and waits without
holding a worker. A person answers with the API, a client or the dashboard; the
step goes on with the answer:

```python
answered, answer = ctx.ask("refund", {"action": "refund", "amount": 120},
                           answer_schema={"type": "object", "required": ["approved"],
                                          "properties": {"approved": {"type": "boolean"}}},
                           timeout_ms=86_400_000)
if answered and answer["approved"]:
    ctx.step("refund", "idempotent_mutation", lambda: refund(120))
```

`await ctx.ask(key, question, { answerSchema, timeoutMs })` in JavaScript,
`c.Ask(key, question, answerSchema, timeout)` in Go and
`Loom.Journal.ask(options, key, question, answer_schema: ..., timeout_ms: ...)` in
Elixir do the same.

- **The question:** any JSON (a string, or an object with what the person needs to
  decide). The run's `questions` lists each open one with its `step_id`, `key`,
  `question`, `answer_schema`, `asked_at_unix_ms` and `deadline_unix_ms`; the
  dashboard shows them on the run page as **Waiting for an answer**.
- **The answer:** `Loom.answer/3` (`POST /v1/runs/:id/answers`, `answer` in the
  clients, **Answer question** on the dashboard) with `command_id`, `step_id`, an
  optional `key` (checked against the open question's) and `answer` (JSON). It must
  satisfy `answer_schema` (the input_schema subset, checked before it is accepted:
  `answer_schema_mismatch`) and fit `max_output_bytes`. One with no open question
  is `question_not_waiting`; one after the deadline `wait_expired`.
- **Timeout:** 7 days unless given, at most a year. When it passes, `ask` returns not
  answered (`:timeout` in Elixir, `(False, None)` in Python, `answered: false` in
  JavaScript, `ok == false` in Go) and the code decides what to do.
- **Recorded:** the answer is the journal entry's result, so a later attempt gets
  it back without asking again; the question survives restarts. The audit records
  who answered. The signal name `loom:answer` is reserved: `Loom.signal/3` cannot
  impersonate an answer.
- **Authority:** policy action `answer`; grant it to whoever may decide for the
  agent. `expected_revision` is optional; the same command ID returns the same
  receipt.
- **Payload codec:** questions and answers are not encrypted by the SDK's payload
  codec: people read them and Loom checks them. Put secrets in the step's input
  instead.

### Approving tool calls

An agent's tools can need a person's approval before they run: a refund, an email
to a customer, a deletion. The AI adapters ask for it with `ask`, per tool:

```js
tools: journaledTools(ctx, { issueRefund, sendEmail, search }, {
  effects: { search: "read_only" },
  approval: { issueRefund: true, sendEmail: (input) => !input.to.endsWith("@acme.com") },
}),
```

`journaled_tools(ctx, tools, approval={...})` does the same for the OpenAI Agents
SDK, and `JournaledMCPServer(ctx, server, approval={...})` for its MCP tools (asked
under `mcp/<server>/<call_id>/approval` with the `server` in the question). MCP tools
from the AI SDK's MCP client are ordinary tools, so `journaledTools` covers them. When the model calls such a tool, the step asks under
`tool/<name>/<call_id>/approval` with `{ tool, input, tool_call_id }` and pauses
without holding a worker. The person answers `{ approved, input?, reason? }` (the
answer schema is checked): approved, the tool runs once with the model's input or
the corrected `input`; declined, or unanswered within `approvalTimeoutMs`
(`approval_timeout_ms`, default 7 days), it never runs and the model gets
`{ loom_outcome: "rejected", message, reason }` so it can go on without it
(`onRejected` / `on_rejected` replaces that result, or throws to fail the step). The
answer is recorded, so a later attempt neither asks again nor runs a declined
tool. A rule that is a function decides from the tool's input alone.

The frameworks' own approval (`needsApproval` / `toolApproval` in the AI SDK,
`needs_approval` in the Agents SDK) stops the tool loop and returns to your app,
which must keep the state and resume it. Loom's keeps the run where it is, durable
across restarts; the adapter turns the framework's flag off for the tools it approves.

## Bulk actions on a search

`Loom.bulk_select/3` (`POST /v1/bulk/select`, `bulk_select` in the clients) acts on
every run a search finds, such as stopping all runs of an agent started before a bad
prompt, or rewinding last night's failed runs once a bug is fixed.
`Loom.bulk_preview/3` (`POST /v1/bulk/preview`) says first what it would act on.

```elixir
selection = %{name: "research-agent", status: :failed, tag: "customer:acme"}
{:ok, %{matched: 40, eligible: 40, selected: 40, sample: runs}} =
  Loom.bulk_preview(i, context, %{operation: :rewind, selection: selection})

Loom.bulk_select(i, context, %{schema_version: 1, command_id: "fix-1042", operation: :rewind,
  reason: "tool bug fixed", selection: selection})
```

- **Selection:** the run list filters: `status`, `name` (exact definition name),
  `tag`, `search` (text in the name, host run ID or workflow ID), `where`
  ([search conditions](#searching-runs-by-metadata-and-input)), `worker_build` and
  the creation time range. At least one is needed (`empty_selection`).
- **Operations:**

  | Operation | Applies to runs that are | Each item |
  | --- | --- | --- |
  | `cancel` | running, waiting for approval, paused, suspended or held | cancels the run |
  | `pause`, `unpause` | running or waiting for approval; paused | [pauses](#pausing-a-run) or unpauses it |
  | `resume` | suspended | resumes it |
  | `retry` | suspended | retries its retry-safe attempt |
  | `rewind` | finished | [rewinds](#rewind-from-a-step) from `step_id`, or else from its first step in definition order that did not complete |
  | `message` | running, waiting or paused | sends `value` to its [inbox](#run-inbox-messages-for-agent-sessions) |

- **Bounded batches:** the first `limit` (default 100, at most 1000) matching runs
  the operation applies to, newest first, are the batch's targets, fixed when the
  command is first accepted. A run that matches later is not added; take the next
  batch with a new command ID.
- **Each item** is the ordinary single-run command, with the run's current revision
  and its own permission check, so a refusal (a run that finished meanwhile, a
  denied permission) is that item's result and does not stop the others.
- **Result:** the batch view of `Loom.bulk_result/3`: each target with `accepted`
  (and the command's receipt, such as the new run of a rewind) or `rejected` (with
  the code), and the counts. A batch that ran out of time is `pending`: send the
  same command again to continue it. A changed command under the same ID is
  refused (`idempotency_conflict`).
- **Permissions:** policy action `bulk_select`, then the operation's own for each
  run. The preview needs only `list`.

## Restarts

When an instance restarts (a deploy, a crash, `kill -9`), every run that was active
picks up where it was, unless something it was doing might have happened and
cannot safely be repeated. That case waits for a person, as before.

| In flight when the instance stopped | After the restart |
| --- | --- |
| Nothing (the run was waiting, sleeping or between steps) | Resumes. A message sent, or an event published, to a waiting step while the instance was coming back is taken when the step is reattached. |
| A remote attempt | Watched again. A live worker carries on and reports as usual; a worker that is gone stops renewing its lease, and the step then recovers like any [lost worker](concepts.md#steps-and-attempts) would (an attempt claimed but never started is offered again instead). |
| An embedded attempt of a journaled step whose open calls are all safe to repeat (`read_only`, `idempotent_mutation`, `billable` under `billable: :retry`, or an `uncertain_mutation` its reconcile check settles) | Replaced at once by a new attempt that reuses completed calls and repeats open ones with the same idempotency key. |
| An embedded attempt still queued (admitted, for example, as the run was paused, and never invoked) | Kept: the step takes it up again when it is dispatched. |
| Any other embedded attempt | The run is suspended with `restart_requires_reconciliation`, the step `uncertain`, for an operator to inspect and resume or retry. |

Before it recovers runs, a starting instance cancels every queued attempt that no
step will dispatch: its run or step has finished, or its step has a later attempt.
v0.2.0 could leave such an attempt when a pause landed as a step was admitted; it
held an outstanding-operation slot and kept its run from being cancelled. It was
never invoked, so there is nothing to reconcile, and the instance logs how many it
cancelled. v0.2.0 also kept the slot of an uncertain attempt that inspection had
found safe to repeat, for good once its run ended; with PostgreSQL a start
releases those slots too, and logs how many.

The run records `workflow_recovered` (with the replaced attempt ids) or
`workflow_reattached`. The same limits apply as at any time: the per-step attempt
limit, the run deadline and the run's recorded operation contract (a run whose
operations changed effect or module since it started is suspended).

`restart_recovery: :explicit` on the instance restores the stricter behaviour:
every active run is suspended after a restart. Whenever a run is suspended at a
restart, a queued attempt that was never invoked is cancelled rather than left
`uncertain`: nothing was sent, so there is nothing to reconcile, and resuming the
run gives its step a new attempt. So is a remote attempt no worker started (never
claimed, or claimed without a successful `start`): no worker had permission to
execute it, and it ends `cancelled` with Loom's not-started proof
(`loom:not-started:<attempt>`). Reconciling such an attempt that an earlier
version left `uncertain` records the same proof. The setting is pinned on each run
when it is submitted, so runs started before an upgrade keep the behaviour they
started with. The opt-in `remote: %{recovery: :reattach}` used by
[high availability](high-availability.md) still resumes all-remote runs without
replacing any attempt. Policy hosts see recovery as the `reattach` action; denying
it suspends the run.

Temporal, Hatchet, Inngest and Trigger.dev resume after a server restart by
retrying whatever was running; Loom resumes the same way only where retrying cannot
repeat an effect that might already have happened, and says why when it stops.
The [payment demo](../examples/payment_demo/README.md) kills Loom twice mid-order
and still charges and refunds once.

## Stable provider-call accounting

Enable host `budget_microunits`, operation `reserve_microunits`, and workflow
`max_cost_microunits`; optionally add `limits.max_tokens`. Inside a remote adapter:

```elixir
{:ok, grant} = Loom.Client.Worker.Runtime.reserve_usage(control, call_id, max_units, max_tokens)
# Provider/gateway enforces the grant before spending and durably records its receipt.
{:ok, _} = Loom.Client.Worker.Runtime.capture_usage(control, call_id, units, tokens, receipt_ref)
```

The independent `Loom.Client.Worker` and native `Loom.Workers` expose
`reserve_usage`, `capture_usage` and `usage_status`. Commands carry workflow,
attempt, claim and stable call IDs; reserve adds `max_microunits`/`max_tokens`,
capture adds `microunits`/`tokens`/`receipt_ref`. There are at most 128 calls per attempt.
The call ID is unique within the exact credential scope and instance. Current
`:reserve_usage`, `:capture_usage`, `:usage_status` authority and original claim
identity are required. The policy receives the operation intent, command and
immutable reservation; it must verify provider evidence and receipt binding.

Replay cannot extend a grant's expiry. Parallel reservations share the attempt's
allowance and ancestor token limits. Unknown calls retain liability even when an
operation reports completion. Captures may arrive out of order or after expiry;
they record evidence and never grant new spending. Conflicting capture is rejected,
known overruns remain charged, and overflow blocks further admission. Stable-call
records supersede aggregate worker usage rather than charging twice. Reconciliation
uses that same ledger. Existing explicit, authorized accounting corrections remain
available after settlement. Pricing, plans, Stripe, entitlements and business ledger
postings remain product responsibilities. Host gateways must enforce pre-call
reservations; Loom cannot constrain an unrelated provider call made outside them.

## Resource handover and transactional fencing

`Loom.Leases` and `Loom.Client.Leases` expose `get`, `prepare`, `activate`, `release`.
HTTP uses `POST /v1/leases/{action}`. Prepare supplies `resource_id`, `command_id`,
`expected_fence`, `holder_id`, `ttl_ms` (1–300,000). Activate/release replace holder
and TTL with `receipt_ref`; get needs only `resource_id`. Every action has its own
native policy (`lease_read`, `lease_prepare`, `lease_activate`, `lease_release`).

1. Prepare commits a newer monotonic fence in pending state.
2. The product transaction installs that fence as inactive, revoking the previous
   writer, and commits a receipt bound to resource, fence, holder and deadline.
3. Host policy verifies that receipt; Loom activates the matching pending fence.
4. The product consumes the trusted activation reply only if its installed fence,
   holder and deadline still match. Every business write checks active state,
   fence, holder and expiry in the same transaction as the mutation.

Release similarly needs a product-side revocation receipt. Keep a terminal
revocation tombstone: replaying an old activation reply must never revive a released
fence. A reply is historical evidence, not current authority; check expiry locally.
Takeover rejects an old writer even if its process continues running. Exact command
replay resolves lost replies without inventing another fence. Retain receiver fence
floors and receipts through cleanup. Restoring an older Loom database cannot establish
a safe newer floor; the receiver must reject rollback and admission needs explicit
reconciliation. Automated cross-store restore remains W13. No Atomic business table
or production receiver is modified by this implementation.

## Worker observations and optional tracing

Runtime workers announce their session, monotonic sequence, operation versions,
concurrency and active count. Use a distinct credential actor for each live worker
process. Presence expires after 30 seconds, is discarded after 60 seconds, and is
bounded to 64 identities per exact scope and 1,024 per instance. Restart clears it.
Exact replay does not refresh it; replacement sessions wait for expiry. Application
inventory uses `Loom.Client.Worker.inventory/1` (`GET /v1/workers`) and current
`observe_workers`/`observe_worker` permissions. Observations never confer claim or
execution authority.

Set host and worker runtime `tracing: true`, and client `tracing: true` to propagate
an existing caller context. The shared `loom_trace` package uses OpenTelemetry API
1.5; the host supplies an optional SDK/exporter. Only validated version-00 W3C
`traceparent` crosses boundaries; no baggage, credentials, prompts or payload
attributes are emitted. Recovery inspections link to original execution context.
Tracing defaults off and never changes idempotency or effect evidence.

Use asynchronous batching with a finite queue and export timeout. The qualified
SDK 1.7 queue limit is periodically enforced and can overshoot during bursts;
it is not a strict instantaneous memory ceiling. Hosts needing a hard bound must
supply an exporter/processor with that guarantee. The example exporter caps its
allowlisted artifact at 256 KiB. Export loss and slow exporters must not block or
repeat operations. Never use synchronous network export in storage callbacks.
