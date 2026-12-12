# Loom SDK for JavaScript and TypeScript

`loom-sdk` starts and follows Loom runs, runs remote operations as a worker and
journals [Vercel AI SDK](#vercel-ai-sdk) model and tool calls, from
Node 18+ (the stream reader also runs in browsers). It has no dependencies, uses
`fetch` and ships TypeScript declarations. Journaled handlers record each model or
tool call, so a later attempt reuses completed work instead of repeating it. They can
also sleep, wait for signals and start child runs without holding a worker.

```sh
npm install loom-sdk               # a release, from npm
npm install ./packages/loom_js     # from this checkout
```

Each release also carries the package as `loom-sdk-<version>.tgz`, which
`npm install` takes as a path or URL.

## Start runs

Use an application credential:

```js
import { Client } from "loom-sdk";

const loom = new Client({ url: "https://loom.example", token: () => readAppToken() });

const { workflow_id } = await loom.submit({
  command_id: "order-42", workflow: "research", version: "1",
  host_run_id: "order-42", input: { question: "..." }, priority: "high",
  tags: ["customer:acme"],          // filter later with listRuns({ tag: "customer:acme" })
});

// Up to 100 runs in one call; each item is accepted or rejected on its own, in order.
const { runs } = await loom.submitMany(items);
for (const run of runs) if (run.status === "rejected") console.warn(run.command_id, run.error.code);

const run = await loom.getRun(workflow_id);
await loom.signal(workflow_id, { command_id: "approve-42", expected_revision: run.revision,
  step_id: "agent", signal_name: "approved", value: { by: "reviewer" } });
```

| Method | Route |
| --- | --- |
| `submit(body)` | `POST /v1/runs`; `idempotency_window_ms` makes `command_id` deduplicate only for that long ([idempotency window](../loom_server/API.md#idempotency-window)); `start_at_unix_ms` or `delay_ms` [starts it later](../loom_server/API.md#delayed-start) |
| `submitMany(runs)` | `POST /v1/runs/bulk` |
| `getRun(id)`, `listRuns(query)` | `GET /v1/runs/{id}`, `GET /v1/runs`; `query.where` takes [search conditions](../../docs/execution-primitives.md#searching-runs-by-metadata-and-input) on metadata and input |
| `answer(id, { command_id, step_id, key?, answer })` | `POST /v1/runs/{id}/answers`: [answer a question](../../docs/execution-primitives.md#asking-a-person-from-agent-code) a step asked |
| `rescheduleTimer(id, { command_id, step_id, wake_at_unix_ms \| delay_ms, reason })` | `POST /v1/runs/{id}/reschedule`: [move a sleeping or waiting step's timer](../../docs/execution-primitives.md#moving-a-steps-timer) |
| `setBreakpoints(id, { command_id, breakpoints: [{ step_id, key_prefix? }] })` | `POST /v1/runs/{id}/breakpoints`: [where the run pauses by itself](../../docs/execution-primitives.md#breakpoints); `submit` takes `breakpoints` too |
| `resolveStep(id, { command_id, step_id, outcome, output?, reason })` | `POST /v1/runs/{id}/resolve-step`: [complete or skip a stuck step](../../docs/execution-primitives.md#completing-or-skipping-a-stuck-step) |
| `signal(id, body)`, `cancel(id, body)`, `resume(id, body)` | `POST /v1/runs/{id}/signals`, `/cancel`, `/resume`; without `expected_revision` they act on the run's current revision (read again if the run moved on meanwhile) |
| `waitFor(id, { statuses?, timeoutMs? })` | Reads the run until it finishes (or reaches one of `statuses`) |
| `events(id, { afterSequence, limit, types })`, `journal(id, stepId)` | `GET /v1/runs/{id}/events`, `/steps/{step}/journal` |
| `completeWaitpoint(token, value)`, `publishEvent({ event_id, type, payload })` | `POST /v1/waitpoints/{token}`, `POST /v1/events` |
| `createSchedule`, `schedules`, `schedule`, `setSchedule`, `triggerSchedule`, `backfillSchedule`, `scheduleHistory`, `scheduleResult`, `scheduledRuns` | [Schedules](../../docs/scheduling.md) (new ones start paused); revision-bound commands read the current revision |
| `createEventTrigger`, `eventTriggers`, `eventTrigger`, `setEventTrigger` | Runs started by published events, with filters and batching |
| `pause(id, { command_id, reason })`, `unpause(id, ...)` | `POST /v1/runs/{id}/pause`, `/unpause`: [pause a run](../../docs/execution-primitives.md#pausing-a-run) |
| `bulkSelect({ command_id, reason, operation, selection, limit? })`, `bulkPreview({ operation, selection })`, `bulkResult(commandId)` | `POST /v1/bulk/select`, `/v1/bulk/preview`, `GET /v1/bulk-commands/{id}`: [act on the runs a search selects](../../docs/execution-primitives.md#bulk-actions-on-a-search) |
| `updateMetadata(id, updates)` | `POST /v1/runs/{id}/metadata`: set or delete the run's metadata keys |
| `scoreRun(id, { score_id, name, value, comment? })`, `scoreSummary({ workflow?, worker_build?, name? })` | [Score a run's result](../../docs/execution-primitives.md#run-scores) and read averages per workflow and build; steps score their own run with `ctx.score(key, name, value)` |
| `sendMessage(id, { message_id, value })` | `POST /v1/runs/{id}/messages`: queue a message for the run's inbox (`ctx.receive`) |
| `query(id, name, args?, { timeoutMs })` | `POST /v1/runs/{id}/queries`: ask the running step's code (`ctx.onQuery`) for live state ([queries](../../docs/execution-primitives.md#queries)) |
| `messageWithStart({ key, workflow, version, host_run_id, input, message_id, value })` | `POST /v1/runs/message-with-start`: message the key's active run, or start it first ([signal-with-start](../../docs/execution-primitives.md#message-with-start)) |
| `replay(id, { command_id, input? })` | `POST /v1/runs/{id}/replay`: the same definition again as a new run |
| `rewind(id, { command_id, step_id, journal? })` | `POST /v1/runs/{id}/rewind`: a finished run again from one step, reusing the other steps' results and unchanged recorded calls |
| `fork(id, { command_id, step_id, step_inputs? })` | `POST /v1/runs/{id}/fork`: the same from a run that is still active, which goes on ([forking](../../docs/execution-primitives.md#forking-a-run-that-is-still-active)) |
| `sendRequest(id, { requestId, stepId, name, value, timeoutMs })` | `POST /v1/runs/{id}/requests`; resolves with the step's response |
| `follow(id, { after, waitMs })` | The run's output stream (see below) |
| `request(method, path, body)` | Any other route in the [HTTP API](../loom_server/API.md) |

Bodies use Loom's wire field names (`command_id`, `expected_revision`). Every write is
keyed by a command or request ID, so a request whose reply was lost is retried with
the same body (`retries`, default 3) and then rejects with `TransportError`. A request
Loom refused rejects with `LoomError`, carrying `status` and Loom's `code` (for example
`flow_limit_reached`). Request IDs are deduplicated across the scope, not per run.

## Run a worker

Handlers serve operations the Loom host registers with `dispatch: :remote`; journaling
needs `journaled: true` (see the [Python SDK](../loom_python/README.md#register-operations-in-the-host)).
Give the worker a credential with only the `:worker` service role.

```js
import { Client, Failed, Worker, isYield } from "loom-sdk";

async function research(ctx) {
  const { question } = ctx.workflowInput;
  const plan = await ctx.step("plan", "billable", () => llm.plan(question), { input: { question } });
  const docs = [];
  for (const [i, q] of plan.queries.entries()) docs.push(await ctx.step(`search/${i}`, "read_only", () => search(q)));
  await ctx.sleep("cool-down", 60_000);                    // frees this worker
  const { signalled } = await ctx.wait("review", "approved", 86_400_000);
  if (!signalled) throw new Failed({ reason: "review timed out" }, { retryable: false });
  for (const [i, doc] of docs.entries()) await ctx.spawn(`summary/${i}`, "summarize", { doc });
  const summaries = await ctx.join("summaries", docs.map((_, i) => `summary/${i}`));
  return { answer: await ctx.step("answer", "billable", () => llm.answer(question, summaries)) };
}

const worker = new Worker(new Client({ url: "https://loom.example", token: readWorkerToken }),
  { "agent.research": { 1: research } },
  { labels: { gpu: "a100", zone: "eu-1" }, concurrency: 4 });

const stop = new AbortController();
process.on("SIGTERM", () => stop.abort());
await worker.run({ signal: stop.signal });   // idle discovery waits for new work (waitMs, default 5000)
```

| Call | What it does |
| --- | --- |
| `ctx.step(key, effect, fn, { input })` | Runs `fn` (sync or async) once and records its JSON result; later attempts get the recorded result. `effect` is `read_only`, `billable`, `idempotent_mutation` or `uncertain_mutation`. Throw `new StepFailure(result)` inside `fn` to record a failure (rejects with `StepError`). |
| `ctx.step(key, effect, fn, { compensate: { operation, version, input } })` | Registers the call's [saga](../../docs/execution-primitives.md#sagas-undo-completed-work) undo: if the run fails, is cancelled or rejected after the call completed (or with an uncertain outcome), a compensation run calls that operation, newest undo first. |
| `ctx.sleep(key, durationMs)` | Pauses the step without holding the worker. |
| `ctx.sleepUntil(key, date)` | Pauses until a `Date` or Unix milliseconds, at most a year away; the time is recorded, so replays match. |
| `ctx.step(key, effect, fn, { circuitBreaker, waitMs })` | Holds the call while the instance's [circuit breaker](../../docs/execution-primitives.md#circuit-breakers) is open: waits in the worker up to `waitMs` (default 10 s), then pauses the step and asks again when it resumes. An error thrown from `fn` counts as a failure of the dependency. |
| `ctx.rateLimit(key, limiter, { units, limitKey, waitMs })` | Takes units from a [shared rate limiter](../../docs/execution-primitives.md#shared-rate-limits) before a call, such as a model request counted in tokens; waits in the worker up to `waitMs` (default 10 s), then pauses the step until they refill. Resolves `{ units, remaining }`; replays reuse the grant. |
| `ctx.settleRateLimit(acquiredKey, usedUnits)` | Refunds or charges the difference between acquired and used units, once. |
| `ctx.getMemory(key, store, k)`, `ctx.putMemory(key, store, k, value, { expectedRevision, ttlMs })`, `ctx.listMemory(key, store, { prefix, after, limit })`, `ctx.deleteMemory`, `ctx.updateMemory(key, store, k, fn)` | Read and write [durable memory](../../docs/execution-primitives.md#durable-memory): keyed JSON state per scope that outlives runs, read and written once per entry; a failed `expectedRevision` resolves `{ written: false, revision }`. `client.getMemory`/`listMemory`/`putMemory`/`deleteMemory` use it from outside a run. |
| `ctx.log(level, message, fields)` | Appends a structured log line to the run's output stream (channel `log`). |
| `ctx.map(key, items, fn, { effect, concurrency })`, `ctx.parallel({ key: fn })`, `ctx.fanOut(key, name, inputs)` | Many journaled calls at once, bounded and replayed per item; one child run per input, joined ([parallel calls](../../docs/execution-primitives.md#parallel-calls-in-code)). |
| `ctx.wait(key, signalName, timeoutMs, { schema })` | Pauses until a signal for this step arrives; resolves `{ signalled, value }`. With `schema`, Loom refuses signals that do not satisfy it ([schemas](../../docs/execution-primitives.md#signal-and-message-schemas)). |
| `ctx.continueAsNew(input)` | Starts a run of the same definition with `input` (fresh deadline and journal) and ends the handler; the step completes with `{ continued_as }`. For sessions that would outgrow one run. |
| `ctx.setMetadata(key, value)`, `ctx.updateMetadata(updates)` | Update the run's metadata (progress, phase) that clients read with the run; last write wins, not journaled. |
| `ctx.onQuery(name, fn)` | Answers `client.query(runId, name, args)` with `fn(args)` while this attempt runs; nothing is recorded. |
| `ctx.receive(key, { timeoutMs })` | Takes the next message sent to the run (`client.sendMessage`), in order and once: `{ message_id, sequence, value, sent_at_unix_ms }`. Pauses until one arrives, or resolves null after `timeoutMs`; with 0 it never waits. |
| `ctx.waitAny(key, { reply: { message: true }, ok: { signal: "approved" }, paid: { event: "order.paid", match } }, { timeoutMs })` | The first of up to 8 signals, messages or events: `{ name, value }`, or `{ name: "timeout" }` ([first of several](../../docs/execution-primitives.md#waiting-for-the-first-of-several-things)). |
| `ctx.waitForEvent(key, type, { match, timeoutMs })` | Pauses until the next published event of `type` whose payload matches every condition (at most 8, such as `{ path: ["total"], gte: 500 }`; operators are `equals`, `notEquals`, `in`, `notIn`, `gt`, `gte`, `lt`, `lte`, `exists`, `contains`, `startsWith`, see [conditions](../../docs/execution-primitives.md#conditions)); resolves `{ received, event: { id, type, payload } }`. |
| `new Workflow(name, version)` from `loom-sdk/definitions` | Build the workflow-v1 definition in code and `save(dir)` it for the host or dev server ([definitions in code](../../docs/authoring.md#definitions-in-code)). |
| `replay(client, runId, stepId, handler)` | Replay a recorded step against the handler's current code, with no effects ([checking a change](../../docs/worker-versioning.md#checking-a-change-against-recorded-runs)). |
| `ctx.step(key, effect, fn, { retry: { maxAttempts, initialDelayMs?, backoffFactor?, maxDelayMs? } })` | Runs the call again after it throws, by its own policy, without failing the attempt. Waits at least as long as a provider's `Retry-After` asks ([per-call retries](../../docs/execution-primitives.md#per-call-retries)). |
| `ctx.step(key, effect, fn, { outputSchema })` | Checks the call's completed result against a schema; a mismatch is recorded as the call's failure ([output validation](../../docs/execution-primitives.md#output-validation)). |
| `ctx.ask(key, question, { answerSchema?, timeoutMs? })` | Ask a person and wait for the answer: `{ answered, answer }` ([asking a person](../../docs/execution-primitives.md#asking-a-person-from-agent-code)). |
| `ctx.patched(changeId)` | Whether this step runs code patched under `changeId`: false for a run that went past that point on older code ([changing code in flight](../../docs/worker-versioning.md#changing-code-while-runs-are-in-flight)). |
| `ctx.spawn(key, name, input, { detached? })` | Starts a child run of a definition declared in the step's `spawn`; resolves its workflow ID. With `detached: true`, a [detached run](../../docs/execution-primitives.md#runtime-children-and-detached-runs) that outlives this one. |
| `ctx.join(key, spawnKeys)` | Pauses until those children finish; resolves `{ [key]: { status, workflow_id, output } }`. |
| `ctx.emit(channel, data)` | Appends JSON `data` to the run's output stream; resolves its sequence. |
| `ctx.respond(key, value)` | Answers the [request](../../docs/execution-primitives.md#synchronous-requests) that resumed the wait recorded under `key`; requests sent while the step is busy queue for its next wait. |
| `ctx.signal` | An `AbortSignal`, aborted when Loom requests cancellation (`reason` `"cancel_requested"`) or the lease cannot be renewed (`"lease_lost"`); pass it to `fetch` and model calls. |

Keys must be stable and unique within the step: Loom matches them across attempts and
rejects a recorded key reused with a different effect or input (`journal_divergence`).
The first `sleep`, `wait` or `join` ends the attempt by throwing `Yield`; Loom resumes
the step on a new attempt, which replays the journal up to that point. Code before a
pause runs again, so put anything with effects inside `ctx.step`. Rethrow `Yield` from
your own `catch` blocks (`if (isYield(e)) throw e`). If a handler swallows it anyway,
the attempt still ends as yielded, and further journal calls in that attempt throw
`Yield` again.

| Worker option | Meaning |
| --- | --- |
| `labels` | Up to 16 string pairs, matched against a step's `placement`: a worker without the `require`d labels neither sees nor can claim the attempt, and attempts that `prefer` its labels are offered first. |
| `instance` | Names this process for `sticky` definitions (default: `name`): later steps of a run stay on the instance that ran the last. |
| `buildId` | This deployment's build. Runs pinned to a build are claimed only by its workers, so a deployment never moves a running run onto new code; see [worker versioning](../../docs/worker-versioning.md). |
| `concurrency` | Attempts run at once (default 1). |
| `name`, `heartbeatMs`, `logger` | Claim ID prefix (default `"js"`), lease renewal interval (default 10 s; while the lease holds, the worker keeps trying to reach a server that is restarting), `{ info, warn, error }` (default `console`). |

### How the worker reports outcomes

| Handler result | Reported as |
| --- | --- |
| A JSON value, or `new Result(output, receiptRef)` | `completed` |
| `throw new Failed(output, { retryable: false, retryAfterMs })` | `failed` |
| `ctx.sleep` / `ctx.wait` / `ctx.join` pausing | `yielded` |
| Any other error | `uncertain` with reason `executor_failed` |

For a journaled operation, an unexpected error or a dead worker process is treated as a
lost worker. If every unfinished entry is `read_only`, `idempotent_mutation` or (by
default) `billable`, Loom starts a new attempt (at once for an error, after the
lease for a killed process: 30 s by default, configurable per operation with `lease_ms`): completed calls are not repeated, and an
interrupted model call runs again within the next attempt's budget admission. An
unfinished `uncertain_mutation` call is never run again on its own: the next
attempt calls the step's `reconcile` check, and if nothing can tell whether it took
effect, the call is recorded as uncertain and `step` rejects with `EffectUncertain`
(a `StepError` whose `result` is `{ reason: "outcome_unknown", idempotency_key }`),
now and on every later attempt. Catch it to decide (check, ask the user, or call
again under a new key); unhandled, it fails the step. The host can register
`recovery: %{on_unresolved: :suspend}` to suspend the run for a person instead (for
payments), `%{on_unresolved: :fail}` to fail the step, or `%{billable: :suspend}`
for model calls:

```js
await ctx.step("send-invoice", "uncertain_mutation", () => mail.send(invoice), {
  reconcile: async () => {
    const sent = await mail.find(invoice.id);
    return sent ? { completed: sent } : null;   // or { notStarted: true } to send now
  },
});
```

An unsettled effect throws `UnresolvedEffect`, which ends the attempt `uncertain` with
reason `unresolved_effect`; rethrow it from your own `catch` blocks.

Step functions receive `{ idempotencyKey }`, the same on every attempt of that entry.
Pass it to APIs that deduplicate and declare the step `idempotent_mutation`, so a lost
worker never repeats the effect:

```js
await ctx.step("charge", "idempotent_mutation", ({ idempotencyKey }) =>
  stripe.paymentIntents.create(params, { idempotencyKey }));
```

### Payload encryption

`codec: aesGcmCodec({ keys, current })` on `Worker`, `createPushHandler` and `Client`
encrypts what goes to Loom (inputs, step values, outputs, stream data, messages) and
decrypts what comes back. See [payload encryption](../../docs/payload-encryption.md).
`offloadingCodec({ store: fileBlobStore(dir), inner })` keeps values over 16 KiB in
your storage and sends Loom a reference, so payloads of any size fit
([large payloads](../../docs/payload-encryption.md#large-payloads)).

### Lifecycle hooks

`hooks` (on `Worker` and `createPushHandler`) runs code around every attempt, for
tracing, connection setup or metrics:

```js
const worker = new Worker(client, handlers, {
  hooks: {
    middleware: [async (ctx, next) => withSpan(ctx.attemptId, next)],
    onStart: (ctx) => db.connect(),
    onSuccess: (ctx, output) => metrics.ok(ctx.attemptId),
    onFailure: (ctx, completion) => alert(completion.output),
    onWait: (ctx, completion) => db.release(),
    onComplete: (ctx, completion) => db.release(),
  },
});
```

Hooks run per attempt: a step that pauses (`onWait`) resumes on a new attempt that
starts with `onStart` again. `onStart` and middleware fail the attempt like the
handler when they throw; errors in the later hooks are logged only. `onFailure`
reports a failed or uncertain attempt, which may still be retried; a definition's
`on_failure` handler covers a run that finally fails.

## Serve push invocations

Instead of running a `Worker`, an HTTP function can receive attempts: the Loom host
registers it as a [push endpoint](../loom_server/README.md#push-endpoints) and
invokes it once per attempt. The same handlers work:

```js
// app/api/loom/route.js (Next.js); Vercel, Cloudflare, Deno and Bun take the same handler
import { createPushHandler } from "loom-sdk";

export const POST = createPushHandler({
  secret: process.env.LOOM_PUSH_SECRET,
  handlers: { "agent.research": { 1: research } },
});
```

For Node's `http` or Express, wrap it: `createServer(toNodeHandler(handler))` (mount
it before any JSON body parser, since the signature covers the raw body). For an AWS
Lambda function URL, export `toLambdaHandler(handler)`. The
[platform guide](../../docs/push-endpoints.md) has Vercel, Cloudflare, Lambda and
container examples.

The handler rejects requests whose [Standard Webhooks](https://www.standardwebhooks.com/)
signature is missing, wrong or older than `toleranceS` (default 300 s). It accepts
`secrets: [old, new]` while rotating. It runs the handler with a context whose
journal calls go back to Loom with the invocation's attempt token, and answers with
the completion, mapped as in the worker table above. `ctx.deadlineUnixMs` is when
Loom stops waiting for this invocation and `ctx.remainingMs` what is left. If the
platform kills the function or it times out, Loom treats it as a lost worker: for a
journaled operation the next invocation reuses every recorded call, so keep effects
inside `ctx.step`.

Work can outlast one invocation. Before each new step, if less than `reserveMs` is
left (default 10 % of the invocation, at least 5 s), the handler pauses the step
instead of starting the call (`autoYield`, on by default). Loom invokes the function
again at once, which replays the recorded steps and continues, so a platform limit
never cuts a paid call in half. Each pause counts toward the journal's 64 pauses per
step. Give the endpoint's `timeout_ms` the platform's limit.

With the platform's `waitUntil` (Vercel's `@vercel/functions`, Cloudflare's
`ctx.waitUntil`), the handler answers 202 at once and completes the attempt in the
background with its token:

```js
export const POST = createPushHandler({ secret, handlers, waitUntil });
```

## Vercel AI SDK

`loom-sdk/ai` journals [AI SDK](https://ai-sdk.dev) model calls and tool executions
inside a handler, so an agent loop that loses its worker resumes on a new attempt
without repeating (or paying for) the calls it already made. It has no dependency on
`ai`; it is tested with `ai` 7.

```js
import { generateText, stepCountIs, tool } from "ai";
import { openai } from "@ai-sdk/openai";
import { journaledModel, journaledTools } from "loom-sdk/ai";

async function research(ctx) {
  const { text } = await generateText({
    model: journaledModel(ctx, openai("gpt-5")),
    tools: journaledTools(ctx, { search, sendEmail }, { effects: { search: "read_only" } }),
    stopWhen: stepCountIs(8),
    prompt: ctx.workflowInput.question,
    abortSignal: ctx.signal,
  });
  return { text };
}
```

- **Model calls.** Each `doGenerate` or `doStream` call is one journal entry, keyed
  `model/0`, `model/1`, … in call order (`prefix` or `key` to change), with effect
  `billable` (`effect` to change). Its input is the model name and a SHA-256 digest
  of the call parameters, so if a later attempt sends a different prompt under the
  same key, it fails with `journal_divergence` instead of reusing an unrelated answer.
  The record omits raw request and response bodies (`keepRaw: true` keeps them) and
  revives dates and bytes on replay. A recorded stream is replayed with its text
  deltas merged; a live stream passes through as it arrives.
- **Tool calls.** Each tool's `execute` is keyed `tool/{name}/{toolCallId}`. The call
  ID comes from the recorded model response, so it is the same on every attempt.
  Tools default to `uncertain_mutation`; declare read-only or idempotent tools in
  `effects` so Loom can repeat them after a lost worker. Tools without `execute` are
  left unchanged, and a tool that streams preliminary results is recorded with its
  final one. On Node 20+, the tool's `abortSignal` also aborts on Loom cancellation.
- **Failures.** A model or tool error leaves its entry open and propagates. Loom
  then decides by effect: open `read_only`, `idempotent_mutation` and (by default)
  `billable` entries run again on a new attempt, and an open `uncertain_mutation`
  call is settled by its `reconcile` check or, when nothing can tell, returned to the
  model as `{ loom_outcome: "unknown", message, idempotency_key }`: the model learns
  the action may already have happened instead of the run stopping or the tool running
  twice (`onUncertain` replaces that result). Tools receive the entry's idempotency key as
  `options.loomIdempotencyKey`; forward it to APIs that deduplicate and declare the
  tool `idempotent_mutation` in `effects`. Tools that stay `uncertain_mutation` can
  take a check in `reconcile: { sendEmail: (input, { idempotencyKey }) => … }` that
  settles a call a lost attempt left open. An entry's recorded value is limited to 64 KiB,
  and a step to 256 entries and 1 MiB.

- **Approval.** `approval: { refund: true, sendEmail: (input) => !input.to.endsWith("@us.com") }`
  asks a person before those tools run. The step pauses on the question (no worker
  held) and the tool runs once with the approved, or edited, input, or never: a
  declined or unanswered call returns `{ loom_outcome: "rejected", message, reason }`
  to the model (`onRejected` replaces it). Unlike the AI SDK's own approval, the tool
  loop does not stop and return to your app ([approving tool calls](../../docs/execution-primitives.md#approving-tool-calls)).

- **MCP tools.** Tools from an [MCP client](https://ai-sdk.dev/docs/ai-sdk-core/mcp-tools)
  (`@ai-sdk/mcp`) are ordinary tools with `execute`, so
  `journaledTools(ctx, await mcpClient.tools(), { effects })` journals each MCP tool
  call under `tool/{name}/{toolCallId}` like any other. MCP annotations are hints, so
  declare read-only tools in `effects` yourself.

- **Rate limits.** `rateLimit` makes every model call take units from [shared rate
  limiters](../../docs/execution-primitives.md#shared-rate-limits) first, so all
  runs together stay under the provider's request and token limits:

  ```js
  journaledModel(ctx, openai("gpt-5"), { rateLimit: [
    { limiter: "openai-rpm" },
    { limiter: "openai-tpm", units: estimateTokens, limitKey: account, settle: "tokens" },
  ] });
  ```

  `units` is a number or a function of the call parameters (`estimateTokens` counts
  about four characters per prompt token plus `maxOutputTokens`); `settle: "tokens"`
  then corrects the take by the response's total tokens (a function of the result
  gives other units). A long wait for units pauses the step without holding the
  worker. Grants and settlements are journaled with the call, so a replay takes none.
- **Cache.** `cache: { ttlMs }` reuses a response another run in the same scope
  recorded for the same model and parameters ([cross-run
  cache](../../docs/execution-primitives.md#cross-run-cache)); use it for
  deterministic calls. `ctx.step(key, effect, fn, { input, cache: { ttlMs } })` does
  the same for any read-only or billable call.
- **Circuit breaker.** `circuitBreaker: "openai"` guards every model call with the
  instance's [circuit breaker](../../docs/execution-primitives.md#circuit-breakers):
  while the provider is failing and the breaker is open, calls wait (or pause the
  step) instead of failing. `ctx.step(key, effect, fn, { circuitBreaker, waitMs })`
  does the same for any call.

`journalMiddleware(ctx, options)` is the same journaling as middleware for
`wrapLanguageModel({ model, middleware })`, to combine with other middleware.

## Follow a run from a React app

Show a run live in the browser without giving the browser an application
credential. Your backend mints a run read token, which reads that one run and its
stream until it expires:

```js
// backend, with an application credential
const { token } = await client.createReadToken(runId, { ttlSeconds: 3600 });
```

```jsx
// frontend
import { useRun } from "loom-sdk/react";

function Progress({ runId, token }) {
  const { run, entries, finished, error } = useRun(runId, { url: LOOM_URL, token, channels: ["log"] });
  if (error) return <p>{error.message}</p>;
  return (
    <section>
      <p>{run?.status ?? "starting"}</p>
      {entries.map((e) => <pre key={e.sequence}>{JSON.stringify(e.data)}</pre>)}
      {finished && <pre>{JSON.stringify(run.steps.at(-1)?.output)}</pre>}
    </section>
  );
}
```

`useRun` refreshes the run (status, steps, output) every `pollMs` (default 2000)
and follows its output stream (`stream: false` to skip it, `channels` to filter)
until the run finishes; `useRunStream` returns only the entries. React (18 or
later) is an optional peer dependency of `loom-sdk/react` only. Outside React,
`watchRun({ url, runId, token, onUpdate })` does the same with a callback.
The server needs a `read_tokens` secret and the browser's origin in `cors`; see the
[server README](../loom_server/README.md#run-read-tokens-and-cors).

## Follow a run's output stream

`streamRun` and `followRun` follow a run's durable output stream (progress, partial
results or model tokens) from a browser or Node:

```js
import { followRun, streamRun } from "loom-sdk";

const { after, workflowStatus } = await followRun({
  url: "/loom",                 // your host's proxy, or the Loom service URL
  runId,
  token: () => session.loomToken,   // or headers: { ... } for a cookie-based proxy
  onEntry: (entry) => render(entry.channel, entry.data),
});
// The run finished: fetch its result from your backend.

for await (const entry of streamRun({ url, runId, token, after: lastSeen })) {
  lastSeen = entry.sequence;     // persist to resume exactly here after a reload
}
```

`client.follow(runId, { after })` is the same iterator with the client's URL and
credential. Each entry has `sequence`, `channel`, `data`, `step_id`, `attempt_id` and
`at_unix_ms`. Entries are never dropped: everything a run emitted is returned in order,
including entries written before the client connected. After a network error the
reader reconnects with exponential backoff and resumes after the last entry it
delivered, so nothing is skipped or repeated. An HTTP error (for example 401 or 403)
is thrown as `LoomStreamError` (a `LoomError`) with `status` and Loom's `code`.

Requests use `GET /v1/runs/{id}/stream` with a long-poll wait (`waitMs`, default
20 s), so new entries arrive within about 100 ms without a persistent connection.
The stream ends once the run has finished and every entry was read. It shows
progress; the run's own output is its result.

Use an application credential with read access to the run. Browsers should not hold
Loom service credentials: route the request through your backend, which
authenticates the user and forwards it, or issue a short-lived scoped token.

## Test

`TestEnv` from `loom-sdk/testing` runs a workflow against a local [dev
server](../../docs/getting-started.md#local-development-server) with your handlers,
in the test process: time is skipped while the run waits on time alone, calls can
be mocked by key, and the run is returned when it finishes or waits for someone
([test kit](../../docs/testing-failures.md#testing-workers-with-the-test-kit)):

```js
const run = await new TestEnv().run("research", "1", { topic: "loom" },
  { "agent.research": { 1: research } }, { mocks: { search: { hits: 3 } } });
assert.equal(run.status, "completed");
```

Against a dev server (`mix loom.serve --skip-time`), workflows that sleep or back
off finish at once; `client.advanceTime(ms)` and `client.skipTime()` move its
virtual clock by hand.

```sh
npm test                                # unit tests; integration tests skip without LOOM_URL
python3 scripts/check_python_worker.py  # both SDKs against a disposable Loom host
```

The runner starts an in-memory host and runs every `test/*.test.js` file one at a
time, including a demo that kills a worker process after three journaled calls and
checks that a second worker finishes the run without repeating them. Set
`LOOM_AI_SDK_DIR` to a directory with `ai` installed
(`npm install --prefix <dir> ai@7`) to also run the AI SDK tests, which include
`generateText` with a tool loop on a real host.
