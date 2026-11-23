# Proposal: agent step contract

**Status:** J1 implemented on `main`, 22 November 2026 (journal storage in schema 16,
embedded and HTTP begin/commit, automatic recovery after worker loss, journal reads
and the dashboard Calls panel). J2 is also implemented: in-code sleeps and waits
end the attempt as `yielded`, wait outcomes are recorded separately from signal
values, and yields are excluded from attempt limits (at most 64 per step). J3 is implemented for spawn and join: steps declare spawnable definitions,
children inherit scope, deadline and budget, joins yield until all finish, and a
stopping parent cancels them. The first non-Elixir SDK is the
[Python worker SDK](../../../packages/loom_python/README.md), whose release test is the
worker-loss demo from acceptance item 1. The declarative `map` step is implemented ([fan-out](../../execution-primitives.md#fan-out-over-a-list)). J1 differs from this text in three ways: journaling is
enabled by the registration flag alone (no per-step `journal` field), every entry
effect class is accepted under that attestation, and automatic recovery covers worker
loss while the coordinator runs; a node restart still follows the configured recovery
mode. Phase 2 of the
[competitive parity plan](../roadmap.md#competitive-parity-and-agent-execution-plan).

## Problem

Agents do not follow a graph known before the run. They loop, choose the next model
or tool call from the previous result, spawn sub-agents and wait for people. Loom
runs each operation step as one opaque attempt. If a worker dies after its third
model call, Loom correctly marks the attempt uncertain and suspends the run, but a
later attempt must repeat all three calls, and an operator must intervene even when
nothing unsafe was in flight.

Inngest (`step.run`), Temporal (activities inside replayed workflows) and Hatchet
(durable tasks) let completed sub-steps be reused after a failure. Developers
expect this before they consider anything else. Loom should offer the same benefit
without deterministic replay of arbitrary code, which would conflict with the rule
that a restart never authorizes repeating an uncertain effect.

## Proposal summary

Add a durable **journal** of sub-steps inside an operation step. Worker code wraps
each model call, tool call, sleep, wait or child spawn in a journal entry identified
by a stable key. Before the effect, Loom records the entry's intent. After it, Loom
records the result. A later attempt of the same step receives the journal: completed
entries return their recorded result without running again, and open entries are
resolved by effect class. When no unsafe entry is open, Loom can start the next
attempt automatically after a worker loss instead of suspending the run.

```python
# Illustrative Python worker; the Elixir SDK gets the same contract.
async def research(ctx, envelope):
    plan = await ctx.step("plan", effect="billable", fn=lambda: llm.plan(envelope.input))
    for i, query in enumerate(plan.queries):
        docs = await ctx.step(f"search/{i}", effect="read_only", fn=lambda: search(query))
    await ctx.sleep("cool-down", ms=60_000)          # releases the worker slot
    answer = await ctx.step("answer", effect="billable", fn=lambda: llm.answer(docs))
    return ctx.completed({"answer": answer})
```

## Contract

### Opt-in and trust

- A registration declares `journaled: true`. This is a trusted host attestation that
  every external effect of the operation goes through the journal. Without it, Loom
  cannot know that an attempt left no unjournaled effect, so today's rules apply.
- A step declares `journal: %{max_entries: 1..256}` within the definition. Validation
  rejects `journal` on non-journaled registrations, as retry policies are rejected on
  ineligible effects today.
- Each entry declares its own effect class from the existing four. The entry's class
  cannot be weaker than the host allows for that operation: the registration lists
  the entry effect classes it permits.

### Entry identity and divergence

- Keys are author-chosen strings (1–256 bytes), unique within the step. The SDK
  derives `search/0`, `search/1` and so on for repeated names.
- An entry binds its key, kind (`call`, `sleep`, `wait`, `child`), effect class and
  input digest. Asking for an existing key with a different kind, effect or input
  digest is a **divergence**: the attempt fails with `journal_divergence`, which is
  final and is never retried automatically. Code changes that alter the sequence
  need a new definition version.

### Durability and protocol

- `begin(key, kind, effect, input_digest)` commits the entry intent in the same
  transaction as an event, before the worker performs the effect. It returns
  `new`, `completed(result)`, `failed(result)` or `open(previous_intent)`.
- `commit(key, outcome, result, receipt_ref)` records a bounded result (at most
  64 KiB per entry and 1 MiB per step). Exact replay returns the original reply;
  a conflicting commit is rejected, as for worker completions today.
- Billable entries link to the existing stable-call usage ledger: the entry key is
  the `call_id`, so reservations, captures and unknown usage keep their current
  rules. This reuses the existing limit of 128 calls per attempt.
- HTTP: `POST /v1/worker/journal/begin` and `/commit`, bound to the same attempt
  and claim identity as other worker routes. Embedded: `Loom.Journal.step/4`.
- Storage: a new `attempt_journal` table keyed by workflow, step and entry key, so
  entries outlive individual attempts. This needs schema 16 and an explicit migration.

### Resolving open entries on the next attempt

| Open entry effect | Next attempt behavior |
| --- | --- |
| `read_only` | Run again. |
| `idempotent_mutation` | Run again with the entry key as the idempotency key; the receiver must deduplicate. |
| `billable` | Run again only with a provider idempotency key or verified no-charge evidence. Otherwise the attempt stays uncertain. |
| `uncertain_mutation` | Attempt stays uncertain. The host's `inspect` can resolve the entry to completed or failed, after which recovery proceeds. |

**Automatic recovery after worker loss:** if a journaled attempt is lost (lease
expiry, crash or restart) and every open entry is in the first two rows, Loom
records the attempt as recovered and admits the next attempt automatically. The new
attempt uses the normal admission checks and a new generation. Otherwise the run
suspends as it does today, and the dashboard names the exact open entry. This is
the main behavior change, and it applies only to registrations that declare
`journaled: true`.

### Sleeps and waits inside code

`ctx.sleep(key, ms)` and `ctx.wait(key, signal_name, timeout_ms)` commit the entry,
then end the attempt with a new `yielded` outcome. The step moves to
`sleeping`/`waiting_signal` with a durable deadline and releases its worker slot.
When it wakes, the next attempt replays the journal to the yield point. A wait
timeout is a recorded outcome the code can branch on. Yields are bounded per step
(for example 64) and count against the workflow deadline, not against `max_attempts`.

### Runtime children and fan-out

- `ctx.spawn(key, workflow, version, input)` submits a child from the host's
  registered definitions only, never a submitted graph. It reuses the existing child
  machinery: deterministic identity from the entry key, the parent's scope and
  deadline, and descendant budgets counted against every ancestor.
- `ctx.join(keys)` yields until the children finish and records their outputs.
- The definition bounds runtime children per step and in total, within the existing
  64-children and depth-8 tree limits.
- A declarative `map` step kind (`over` a list output, `max_items`, one child
  definition) covers fan-out without worker code and lowers to the same records.

## Observability

- The run view gets a **Calls** tab per attempt, showing journal entries in order:
  key, kind, effect, status, duration, usage link and receipt. It also marks
  entries that were reused from an earlier attempt.
- Events: `journal_entry_started`, `journal_entry_completed`, `attempt_yielded`,
  `attempt_recovered`.
- Entry inputs and results follow the existing payload redaction and visibility rules.

## Acceptance

1. **Worker loss:** kill a Python worker after its third journaled model call. The
   next attempt starts automatically, reuses the three results without new provider
   calls or charges, and completes.
2. **Unsafe open entry:** lose a worker while an `uncertain_mutation` entry is open.
   The run suspends, the dashboard names that entry, and host inspection resolves
   it before recovery.
3. **Lost replies:** drop the reply to `begin` and to `commit`. Exact replay returns
   the original reply and creates no duplicate entry.
4. **Divergence:** change the code between attempts so a key's input digest
   differs. The attempt fails with `journal_divergence` and does not retry.
5. **Sleep:** sleep for 60 s across a coordinator restart on PostgreSQL. The worker
   slot is released during the sleep, and the step resumes after the deadline.
6. **Wait timeout:** a wait times out and the code takes the timeout branch.
7. **Fan-out:** fan out to N children within the bound, with one child failing.
   The join reports per-child outcomes, the shared budget holds, and N+1 children
   are rejected.
8. **Isolation:** a worker credential for another scope cannot read or write the journal.

## Delivery slices

1. **J1:** journal storage, `begin`/`commit`, embedded and HTTP APIs, automatic
   recovery after worker loss, Calls tab. Acceptance 1–4 and 8.
2. **J2:** yields for sleeps and waits. Acceptance 5–6.
3. **J3:** runtime children, joins and the `map` step. Acceptance 7.
4. **First non-Elixir SDK** built on J1–J2, with the worker-loss demo as its
   release gate.

## Open questions

- Should a journaled operation keep step-level automatic retry, or should retrying
  failed entries move to per-entry retry policies? The proposal keeps both: entries
  may declare their own bounded retry, and the step policy still applies to the
  whole attempt.
- How long should journals be retained after the run ends, and how do they appear
  in verified archives?
- Does `yielded` need its own capacity accounting, or is releasing the
  outstanding-operation slot during a yield enough?
- How should generate/verify loops use the journal: as journaled operations, or
  stay unchanged?
