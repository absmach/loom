# Draft: one agent workflow under failure, in Loom, Temporal and Hatchet

**Status: draft, not for publication.** The Loom column is measured with the
[harness](../../scripts/failure_comparison/README.md) (28 November 2026); the raw
results are in [comparison-results](comparison-results/). The Temporal and Hatchet
columns state what their documentation says, with links. We have not reproduced
them yet. The [reproduction plan](#reproduction-plan) lists what must be measured
before any of this is published or used for a leadership claim (see the
[roadmap](roadmap.md)).

## The workflow

One agent step, as a customer would write it:

1. `plan`: a model call (billable, safe to repeat at a cost).
2. `search`: two read-only tool calls.
3. `charge`: an external mutation that must not happen twice (a payment, an email,
   a merged pull request).
4. `answer`: a model call that returns the result.

We inject three failures:

- **A. Worker loss.** The worker process is killed (`SIGKILL`) after `plan` and
  both searches have returned.
- **B. Lost reply after a committed effect.** `charge` succeeds at the provider, but
  the worker dies before it records the result.
- **C. Revoked authority.** While the run is in progress, the access of the user who
  started it is revoked.

For each failure we record four things: how often each provider call ran, the
run's final state, what an operator had to do, and how long recovery took.

## Results so far

### Loom, measured

Loom with documented defaults (30 s lease, in-memory storage), the agent as a
Python worker. `default` declares the charge the way Loom's agent adapters declare
a tool (`uncertain_mutation`, no idempotency key); `recommended` declares it
`idempotent_mutation` and passes Loom's per-call key to the provider. Effects are
counted at the provider.

| Scenario | Mode | plan | search/0 | search/1 | charge | answer | Final state | Resumed after |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| A, worker killed as `charge` arrives | default | 1 | 1 | 1 | **0** | 1 | completed, charge reported uncertain | 30 s |
| A | recommended | 1 | 1 | 1 | 1 | 1 | completed | 30 s |
| B, worker killed after the charge committed | default | 1 | 1 | 1 | 1 | 1 | completed, charge reported uncertain | 30 s |
| B | recommended | 1 | 1 | 1 | 1 (2 requests, 1 key) | 1 | completed | 30 s |
| C, starter's access revoked as `search/0` arrives | both | 1 | 1 | 0 | 0 | 0 | failed: the next call was refused (403) | n/a |

What the measurement changed:

- **A, default:** the charge request never reached the provider, but Loom could
  not know that. The open `uncertain_mutation` was not repeated: the agent got
  `EffectUncertain` and, in this harness, answered without charging. So the order
  completed **unpaid**. This is the cost of never repeating an unknown effect: an
  effect that did not happen is not retried either, unless a reconcile check (or
  the model, told the call may have happened) asks the provider. An at-least-once
  system charges once here, correctly; in B it charges twice without a key.
- **C:** the first measurement showed the earlier claim was wrong. Authority was
  re-checked only on claim, start and lease renewal, and the agent made the charge
  9 ms after the revocation and completed. Loom now re-checks the run owner's
  authority before every journaled call too, so the next call after a revocation is
  refused and nothing more happens. Committing a call that had already begun is
  still allowed.

### All three, from documentation (Loom column from tests)


| Failure | Loom (measured, tests on `main`) | Temporal (documented) | Hatchet (documented) |
| --- | --- | --- | --- |
| A. Worker loss | A replacement attempt starts once the lease lapses (at most 30 s). Recorded calls are reused, not repeated: `plan`, `search/0` and `search/1` ran once each and `answer` once. The attempt records `worker_lost`. | Workflow code replays from history on another worker, and completed Activities are not re-run. An Activity in flight is retried after its Heartbeat or Start-To-Close timeout, because the service "can't tell when a Worker crashes". | Workers heartbeat every 4 s. After 30 s without one, in-flight tasks are re-queued for other workers. Durable tasks replay a checkpointed log. A plain task runs again from the start. |
| B. Lost reply after a committed effect | Calls that can repeat safely (reads, model calls, and calls declared `idempotent_mutation` with Loom's stable idempotency key, as for Stripe) run again, as in the other two. A call declared `uncertain_mutation` (an email, a post, most MCP tools) is never repeated on its own. The next attempt's reconcile check can find the effect and record it (0 repeated calls), or confirm it never started and run it. If nothing can tell, the call is recorded `uncertain` and handed to the code as `EffectUncertain`. Through the agent adapters, the *model* is told the action may already have happened, and decides. Suspending for a person is opt-in (`on_unresolved: :suspend`), for payments. | Activities are at-least-once: "always make your business logic Activities idempotent". Temporal suggests an idempotency key built from the Workflow Run ID and Activity ID. Without one, the retry repeats the side effect. Setting Maximum Attempts to 1 gives at-most-once instead. | At-least-once: "a task can run more than once, so your task code should be idempotent". Retries are advised "only for tasks that are idempotent". Idempotency keys deduplicate *runs* within a time window. |
| C. Revoked authority | Every claim, start, heartbeat and journaled call re-checks the run owner's current `execute` authority with the host. After revocation, the next journaled call, start or heartbeat returns 403, and no new call or step starts. | An Authorizer plugin authorizes each API call against namespace-scoped roles (`read`, `write`, `worker`, `admin`). We found no documented mechanism that re-checks the authority of the principal who *started* a run while it executes. | API tokens are tenant-scoped, and roles (OWNER, ADMIN, MEMBER, VIEWER) govern the dashboard and API. We found no documented per-run re-check of the starter's authority. |

The table holds facts from tests and documentation. What they mean for the
comparison:

- **A** is table stakes. All three resume without re-running completed work.
  Loom's durable state is a journal of declared calls. Temporal and Hatchet durable
  tasks use event replay, which requires deterministic workflow code; Loom does not
  replay code. That is a design difference, not a claim that one is better.
- **B** is where the designs differ, and only for calls with no idempotency key.
  All three offer at-least-once with keys. For a call that cannot be deduplicated,
  Temporal and Hatchet repeat it, which is correct when the code is idempotent.
  Loom neither repeats it nor stalls: it asks the reconcile check, then gives the
  uncertainty to the agent, which can check, ask the user or repeat the call
  knowingly.
- **C** is a capability we could not find documented elsewhere. The claim must stay
  "not documented", not "not possible", until it is measured: an application can
  check authority inside its own Activities or tasks.

## Evidence

Loom tests that back the Loom column:

- **A:** [journal_test.exs](../../packages/loom_elixir/test/journal_test.exs), "a lost
  worker after three calls is replaced and the calls are not repeated" (embedded).
  Remote workers: `test_killed_worker_is_replaced_and_no_call_is_repeated` in
  [test_integration.py](../../packages/loom_python/tests/test_integration.py), which
  kills a separate worker process. The same demo runs in JavaScript and Go (`TestIntegrationKilledWorkerIsReplaced`).
- **B:** journal_test.exs, the reconcile tests: "finds the effect records it without
  repeating the call", "knows the effect never started runs the call", "an effect
  nothing can settle is returned to the code by default, never repeated", plus the
  opt-ins "`on_unresolved: :suspend` keeps the run for a person" and
  "`on_unresolved: :fail`". Remote workers:
  [remote_recovery_test.exs](../../packages/loom_server/test/remote_recovery_test.exs)
  ("by default the code records an unsettled effect as uncertain and gets it back").
  Agent adapters: `a tool call that may have taken effect tells the model` in
  [ai.test.js](../../packages/loom_js/test/ai.test.js) and
  `test_a_call_that_may_have_happened_is_reported_to_the_model_not_repeated` in
  [test_openai_agents.py](../../packages/loom_python/tests/test_openai_agents.py).
  Push functions:
  `test_a_lost_invocation_is_replaced_without_repeating_the_paid_call`.
- **C:** [worker_test.exs](../../packages/loom_server/test/worker_test.exs),
  "revocation also rejects receipt replay and context injection". After the run
  owner's `execute` is revoked, the running attempt's start and heartbeat return 403.

Sources for the other columns (read 25 November 2026):

- Temporal: [timeouts and retry policies](https://docs.temporal.io/evaluate/features/timeouts-and-retries),
  [the four Activity timeouts](https://temporal.io/blog/activity-timeouts),
  [Activity execution](https://docs.temporal.io/develop/typescript/activities/execution),
  [error handling](https://docs.temporal.io/best-practices/error-handling),
  [standalone Activities](https://docs.temporal.io/standalone-activity),
  [security features](https://docs.temporal.io/self-hosted-guide/security),
  [Namespaces](https://docs.temporal.io/namespaces).
- Hatchet: [FAQ](https://docs.hatchet.run/v1/faq),
  [architecture and guarantees](https://docs.hatchet.run/v1/architecture-and-guarantees),
  [retry policies](https://docs.hatchet.run/v1/retry-policies),
  [durable tasks](https://docs.hatchet.run/v1/durable-tasks),
  [user roles](https://docs.hatchet.run/v1/user-roles),
  [security](https://docs.hatchet.run/v1/security).

## Design decisions, reviewed for agents

Temporal and Hatchet chose differently on purpose: they are general workflow
engines, and their choices are right for that. Each row says what Loom chose for
agents, what it costs, and what is configurable.

| Decision | Temporal / Hatchet, and why | Loom default for agents | Configurable | Verdict |
| --- | --- | --- | --- | --- |
| Effect classes on calls | None: every Activity or task is at-least-once, so the platform stays simple and correctness lives in idempotent code. | Agent adapters declare for you: model calls `billable` (repeat within budget), tools and MCP calls `uncertain_mutation` (never blindly repeated). Declaring a tool `read_only` or `idempotent_mutation` only makes recovery faster. | Per call, per tool (`effects`), per registration (`recovery`). | Keep. A declaration that is too permissive behaves like Temporal and Hatchet (at-least-once); one that is too cautious costs a tool result telling the model to check. The worst case is parity. Raw `ctx.step` still needs the effect argument. |
| What happens to an effect nothing can settle | Repeat it (at-least-once). | Hand it to the code and the model as `EffectUncertain`; unhandled, the step fails. Nothing waits for a person. | `on_unresolved: :suspend` (a person settles it: payments), `:fail`, `:surface`; `uncertain: :suspend`. | Changed (R3). Suspension was the old default and is now opt-in. |
| Re-running code to recover | Replay: workflow code re-runs against history, so it must be deterministic, and code changes need versioning or patching. | No replay: calls are journaled by key and reused; code may change freely, and a changed input for the same key is reported as `journal_divergence`. | Keys per call (adapters key by call ID). | Keep. Agent code is non-deterministic by nature (model output decides the path), which replay engines push into Activities or child tasks. |
| Detecting a lost worker | Temporal: per Activity, through Heartbeat and Start-To-Close timeouts that you set. Hatchet: about 30 s (4 s heartbeats). | A 30 s lease by default. A handler error recovers at once; only a killed process waits for the lease. | `lease_ms` per instance and per operation (3 s to 10 min). Workers renew at least three times per granted lease. | Changed. Interactive agents can be replaced in a few seconds; workers that pause keep a long lease. The 30 s default matches Hatchet. |
| Authority during a run | API calls are authorized; the starter's authority is not re-checked while a run executes. | The run owner's current authority is re-checked on every claim, start, heartbeat and journaled call. | The host's policy decides. | Keep. An agent acting for a user must stop when the user loses access. It costs one policy call per lease action and per journaled call. |
| HA and scale | Large production fleets, proven over years. | Two processes on one machine and one PostgreSQL primary are qualified. | n/a | Not a decision but missing evidence. Make no scale or HA claim until the open gates in the [roadmap](roadmap.md) are measured. |

## Reproduction plan

What must exist before publication:

1. **The same workflow in each system:**
   - Loom: Python worker.
   - Temporal: Python SDK, with the dev server.
   - Hatchet: Python SDK, with `hatchet-lite`.

   The provider is a local HTTP fixture that counts calls and can be told to commit
   and then hang.
2. **Fault injection by the harness, not the SDK:**
   - A: `SIGKILL` the worker after the third provider call.
   - B: the fixture commits `charge` and then closes the connection, and the worker
     is killed.
   - C: revoke the starter's credential through each system's own mechanism.

   Each system runs with its documented defaults and, separately, with its
   recommended idempotency practice applied.
3. **What to record:**
   - per-call counts at the provider;
   - final run state;
   - time from fault to resumed progress;
   - operator actions;
   - the exact versions used.
4. **Publication:** keep the raw logs with the report, as the other qualification
   reports do, and send the draft to each vendor's community channel for correction
   before publishing.

Memory note for this machine: run one system at a time. The Temporal dev server and
`hatchet-lite` each need a few hundred MB to about 1 GB.
