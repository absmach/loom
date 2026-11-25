# Proposal: push-based HTTP and serverless workers

**Status:** P1 implemented on `main`, 24 November 2026: endpoint configuration,
the dispatcher, Standard Webhooks signing, attempt tokens, completion from a 200
response, same-attempt retry while unreachable, and the JavaScript
`createPushHandler` ([server](../../../packages/loom_server/README.md#push-endpoints),
[SDK](../../../packages/loom_js/README.md#serve-push-invocations)). P2 is implemented
too: automatic pausing before the invocation deadline (a 1 ms sleep keyed per
attempt), 202 completion by the function (`waitUntil`), `throttle: :not_started` for
429/503, address checks with connection pinning, a streamed 128 KiB response limit,
and per-endpoint counters with Prometheus text. P3 is implemented: the Python
`PushHandler` (WSGI, ASGI and Lambda), per-attempt `remote_worker.push` evidence,
dispatcher presence in the worker inventory, a Lambda adapter for JavaScript and the
[platform guide](../../push-endpoints.md). Decided: callbacks with an
attempt token (not re-invocation), independent dispatchers on every node, pausing on
by default with a 1 ms sleep, and no per-endpoint rate limit for now. Phase 5 of the
[roadmap](../roadmap.md#competitive-parity-and-agent-execution-plan).

## Problem

Remote operations reach code today only through pull workers: a long-running
process discovers, claims, heartbeats and completes attempts. Teams that deploy
agents as HTTP functions (Vercel, Cloudflare Workers, AWS Lambda, Cloud Run,
Next.js route handlers) have no long-running process to poll. They must run a
separate worker fleet just to call their own endpoint, or skip Loom.

Serverless functions also stop at a platform time limit (often 10 s to 15 min), can
be killed without notice, and are retried by some platforms on their own. An
agent's model calls easily exceed one invocation. Pushing work must not weaken
Loom's rule that an uncertain effect is never replayed automatically.

## Goals

- Register an HTTPS endpoint for remote operations; Loom invokes it for each
  eligible attempt, and no customer process polls.
- Reuse the remote worker protocol unchanged: the same claims, leases, journal,
  placement, pools, cancellation, scopes and evidence. A pushed attempt is an
  ordinary remote attempt whose worker happens to be Loom's dispatcher.
- A journaled handler survives the platform time limit: a killed invocation is a
  lost worker, and the next invocation reuses recorded calls.
- Same handler code for pull and push in the JavaScript and Python SDKs.

## Non-goals

- Running customer code (that is Airlock's sandbox runner, also phase 5).
- Arbitrary outbound webhooks or notifications (`Loom.Notifier` covers those).
- Exactly-once invocation. Loom guarantees no automatic replay of uncertain
  effects, not that a function runs once; journaling makes repeats cheap and safe.
- Endpoints supplied by API callers. Only the host configures endpoints.

## Proposal

### Registration

The host configures endpoints on `Loom.Server`, like workflows and credentials:

```elixir
push: [
  %{name: "agents-prod", url: "https://agents.example.com/api/loom",
    secret: {:env, "LOOM_PUSH_SECRET"}, scope: scope, operations: [{"agent.research", "1"}],
    labels: %{"runtime" => "vercel"}, max_concurrency: 50, timeout_ms: 300_000}
]
```

Each endpoint gets a dispatcher process under the server's supervisor, running as
a dedicated worker principal (`roles: [:worker]`, actor `push:<name>`, the endpoint's
scope or scopes). The dispatcher authenticates internally, so it holds no credential
an attacker could reuse, and authorization still checks every claim. `labels`
take part in [placement](../../concepts.md) like a pull worker's; `max_concurrency`
bounds in-flight invocations; `timeout_ms` is the platform's limit.

### Delivery

The dispatcher loops like `Loom.Client.Worker.Runtime`: discover with the
endpoint's operations and labels, then for each attempt claim, start, and invoke:

1. `POST` the endpoint with the claim envelope, the attempt identity, the lease
   deadline, the invocation deadline (`min(lease, now + timeout_ms)`), and an
   attempt token (below).
2. While the request is open, the dispatcher renews the lease with heartbeats and
   passes cancellation on to the function's journal calls (`cancel_requested` in
   each reply), so the function needs no heartbeat loop.
3. The response completes the attempt.

| Endpoint response | Recorded as |
| --- | --- |
| 200 with a completion body (`outcome`, `output`, …) | That completion, as from a pull worker |
| 202 Accepted | The function will call `complete` itself with the attempt token; the dispatcher keeps the lease until then or until the token expires |
| Connection refused, DNS or TLS failure before the request was sent | Not started: the claim is released and the attempt is offered again after backoff |
| Timeout, reset, 5xx or a malformed body after the request was sent | Lost worker: the dispatcher reports `uncertain` (`executor_failed`) at once, as SDK workers do for a handler error |
| 4xx other than 408/429 | Lost worker, plus an endpoint error in the attempt evidence |
| 429 or 503 with `Retry-After`, before any journal call | Not started, retried after that delay |

A lost worker follows today's rules exactly. For a journaled operation whose open
entries are all `read_only` or `idempotent_mutation`, Loom starts a new attempt;
otherwise the run suspends for inspection. A non-journaled operation's lost attempt
always suspends. Push endpoints should therefore run journaled operations, and the
docs will say so.

"Not started" needs evidence, not inference. A connection failure before the request
was written is proof. A 429/503 counts only if the function never used its attempt
token (no journal, stream or completion call), which the dispatcher can check. For a
non-journaled operation that still relies on the platform answering 429/503 only
for invocations it did not run, so those operations treat 429/503 as a lost worker
unless the endpoint is configured with `throttle_means_not_started: true`. Anything
ambiguous is a lost worker.

### Request signing and the attempt token

Requests follow the [Standard Webhooks](https://www.standardwebhooks.com/) scheme:
`webhook-id` (the attempt ID and invocation number), `webhook-timestamp`, and
`webhook-signature` (HMAC-SHA256 with the endpoint secret over
`id.timestamp.body`). SDKs reject unsigned or stale (over 5 minutes) requests.
Secrets can rotate: an endpoint accepts up to two secrets during rotation.

The body carries an **attempt token**: an HMAC-signed bearer value (keyed from the
endpoint secret, so any node can verify it without shared state), valid only for
that attempt's `journal_begin`,
`journal_commit`, `stream_emit`, `status` and `complete` routes, and only until
the lease or invocation deadline. It cannot discover, claim, or read other runs. The
function uses it to call back to Loom, so the existing journal and streaming APIs
work unchanged.

### Platform time limits

Each request states its invocation deadline. The SDK's context exposes
`remainingMs` and, before beginning a new (unrecorded) journal entry with less than
a reserve left (default 10 % of the timeout, at least 5 s), yields with a 1 ms
sleep. The attempt ends as `yielded`, and Loom invokes the function again at once
with the journal recorded so far. A long agent therefore spans many short
invocations, and only a call that the platform kills mid-flight is lost. If that
call was `uncertain_mutation`, it is handled as for any lost worker: settled by its
reconcile check or returned to the code as uncertain (an interrupted `billable` call
runs again by default; see
[autonomous recovery](autonomous-recovery.md)).

### SDKs

- JavaScript: `createPushHandler({ secrets, handlers })` returns a Fetch API
  `(Request) => Promise<Response>` for Vercel, Cloudflare, Deno, Bun and Next.js
  route handlers, plus a Node `(req, res)` adapter. Handlers are the same functions
  `Worker` runs.
- Python: `loom_worker.push.handle(body: bytes, headers) -> (status, headers, body)`
  with thin WSGI and ASGI wrappers.

### Observability

Attempt evidence gains a `push` section: endpoint name, invocation number, HTTP
status, latency and error class (never URLs with credentials or response bodies).
The dashboard's worker inventory lists endpoints with in-flight count, recent
errors and the dispatcher's state. Prometheus gets per-endpoint invocation,
error and latency metrics.

### Security

Endpoints are host configuration, never API input. HTTPS is required (loopback HTTP
only in test). No redirects are followed. Requests and responses are bounded (128 KiB
each, like worker routes). Resolved addresses are re-checked on every connection,
and private ranges are refused unless the endpoint allows them, against DNS
rebinding. Secrets come from the environment or the host's secret store, and
never appear in projections, logs or evidence.

## Alternatives considered

- **Re-invoke once per step (Inngest-style).** Loom sends the recorded journal in
  each request; the function replays it, runs the first unrecorded call, and
  returns that call's result instead of calling back. The function needs no route to
  Loom, but every call costs an invocation, payloads grow with the journal (up to
  1 MiB per step), and a new commit-from-response path is needed in the engine. The
  attempt token keeps today's journal API and lets one invocation make many calls.
  It could be added later as an option for functions that cannot reach Loom.
- **Host-side `dispatch: :submit` adapters.** These already exist, but the
  synchronous callback is capped at 5 s and a `running` acknowledgement suspends the
  workflow for explicit inspection. They suit external job systems, not functions
  that should complete the attempt.
- **A thin customer-run relay that polls and calls the function.** This works today
  with `Loom.Client.Worker.Runtime`, but it is the long-running process this proposal
  removes.

## Acceptance

1. **Happy path:** a journaled handler behind `createPushHandler` completes a run
   with no customer process running, on a real host with an HTTP test server.
2. **Platform kill:** the test server kills the invocation after three journaled
   calls. The next invocation reuses all three and completes; no call repeats.
3. **Time limit:** with `timeout_ms` of 2 s and a handler making ten 300 ms calls,
   the attempt yields before the limit and the run completes over several
   invocations, without a suspension.
4. **Not started vs. lost:** connection refusal and a pre-start 503 reoffer the
   attempt; a reset after the first journal call is a lost worker.
5. **Signing:** unsigned, wrongly signed and stale requests are rejected by both SDKs;
   the attempt token cannot read another attempt's journal or discover work.
6. **Placement and capacity:** labels route attempts to the right endpoint;
   `max_concurrency` caps in-flight invocations.
7. **Cancellation:** cancelling a run while invoked shows `cancel_requested` to the
   function on its next journal call, and the attempt ends cancelled.

## Delivery slices

1. **P1:** endpoint configuration, dispatcher, signing, attempt token, sync (200)
   completion and the response table; JavaScript `createPushHandler`. Acceptance 1, 2, 4, 5.
2. **P2:** deadlines and automatic yield, 202 async completion, capacity and
   placement, evidence and metrics. Acceptance 3, 6, 7.
3. **P3:** Python handler, dashboard inventory, documentation for Vercel,
   Cloudflare and Lambda.

## Open questions

- Should the dispatcher run in every server node (each claims independently, as pull
  workers do) or under the coordinator's ownership? Independent dispatchers are
  simpler and already safe because claims are exclusive.
- Is a per-endpoint `max_concurrency` enough, or do endpoints also need a rate limit
  (invocations per second) for platforms that bill or throttle by rate?
- Should automatic yield be on by default for push, and is a 1 ms sleep the right
  primitive or should the journal gain an explicit `continue` kind that does not
  count toward the 64-yield limit?
- Which platforms retry an invocation on their own, and does the SDK need to
  deduplicate by `webhook-id` (the attempt token already makes a duplicate's
  journal calls idempotent)?
