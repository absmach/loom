# Proposal: autonomous recovery of journaled steps

**Status:** implemented on `main`, 24 November 2026. R1: billable retry by default,
the `recovery` registration policy, idempotency keys in the engine and all SDKs. R2:
`uncertain: :reconcile` with the `unknown` begin state and reconcile checks in the
Elixir, JavaScript and Python SDKs (and per-tool in the AI adapter), and
`on_unresolved: :fail`. R3 (25 November 2026): `on_unresolved: :surface`, now the
default with `uncertain: :reconcile`: an effect nothing settles is recorded
`uncertain` and returned to the code and, through the agent adapters, to the model.

## Problem

When a journaled step loses its worker, Loom replaces the attempt only if every open
journal entry is `read_only` or `idempotent_mutation`. An open `billable` or
`uncertain_mutation` entry suspends the run for a person to inspect.

That is right for effects that must not happen twice, but too strict for agents:

- The most common open entry in an agent is a model call, which is `billable`.
  Repeating it costs tokens again but is almost never harmful, and Loom already
  counts the lost call's usage as unknown liability against the budget. Hatchet,
  Temporal, Inngest and Trigger.dev all simply run the step again; an autonomous
  agent on Loom stops and waits for a human instead.
- A tool with a real effect (email, payment, merge) does need care, but a person is
  not the only way to settle it. Many APIs accept idempotency keys, and most effects
  can be checked after the fact ("does this PR exist?").

Goal: **autonomous by default, safe by declaration, humans last.** Loom keeps its
rule that an effect that might have happened is never silently repeated, but no
longer needs a person wherever the platform or the code can settle it.

## Proposal

### Per-operation recovery policy

Operation registrations gain an optional `recovery` map (journaled operations only),
pinned into the run's contract when declared, like `automatic_retry`:

| Key | Values | Default | Meaning |
| --- | --- | --- | --- |
| `billable` | `:retry`, `:suspend` | `:retry` | An open billable entry after a lost worker is taken over and run again by the replacement attempt |
| `uncertain` | `:suspend`, `:reconcile` | `:reconcile` (R3; was `:suspend`) | An open uncertain mutation is handed to the replacement attempt as `unknown`, for the step's reconcile check to settle |
| `on_unresolved` | `:surface`, `:suspend`, `:fail` | `:surface` (R3; was `:suspend`) | What happens when nothing settled it: give the code the uncertainty, suspend for a person, or fail the step so the workflow's own failure handling takes over |

A replacement attempt still needs budget admission, the step's `max_attempts`, the
workflow deadline and an active run, so retried model calls are bounded by the same
controls as any attempt. The lost call's usage stays recorded as unknown.

### Idempotency keys (R1)

Every call entry's `journal_begin` reply carries `idempotency_key`: a stable value
derived from the run, the step and the entry key, the same for every attempt. SDKs
pass it to the step function (`fn({ idempotencyKey })` in JavaScript, a one-argument
function in Python and Elixir). Tools forward it to APIs that deduplicate (Stripe,
most cloud APIs) and can then be declared `idempotent_mutation`, which recovers
automatically. The AI SDK adapter passes it to tools as `loomIdempotencyKey`.

### Reconcile checks (R2)

With `uncertain: :reconcile`, a lost attempt whose open entries are all safe,
retryable billable or reconcilable is replaced. When the replacement reaches the
open entry, `journal_begin` returns `state: "unknown"`, and the SDK calls the step's
`reconcile` function:

```js
await ctx.step("send-invoice", "uncertain_mutation", () => mail.send(invoice), {
  reconcile: async () => (await mail.find(invoice.id)) ?? null,   // { completed: result } | { notStarted: true } | null
});
```

| Reconcile answer | Effect |
| --- | --- |
| `{ completed: result }` | Recorded as completed; the call is not repeated |
| `{ failed: result }` | Recorded as failed |
| `{ notStarted: true }` | The effect did not happen: the call runs now |
| `null` or no reconcile function | Unresolved: the attempt reports `uncertain` with reason `unresolved_effect`, and `on_unresolved` applies |

### Escalation (R2)

`on_unresolved: :fail` turns every unresolved case (a lost worker with an open
unsettleable entry, an inconclusive reconcile, or exhausted attempts) into a failed
step with reason `unresolved_effect`, so fully autonomous workflows never block on a
person. The open entry stays recorded as open for audit.

### Uncertainty for the code (R3)

Suspending for a person is right for a payment, but most agents run unattended, and
the agent itself is usually best placed to decide what an uncertain action means:
check the mailbox, tell the user "I may have sent this already", or send again. At
the same time, repeating the call, which is what at-least-once systems do, is the
classic agent failure (the email sent twice).

With `on_unresolved: :surface`:

1. The replacement attempt gets the open entry as `unknown`, with
   `on_unresolved: "surface"` in the reply, and runs the step's reconcile check.
2. If the check cannot tell (or there is none), the SDK commits the entry with
   outcome `uncertain` and result `{"reason": "outcome_unknown", "idempotency_key"}`
   (only an entry handed over as `unknown` may be committed so), and raises
   `EffectUncertain`, a `StepError`, in the code. Elixir returns
   `{:error, result}`.
3. Every later attempt gets the same recorded uncertainty back; the call is never
   run again by Loom.
4. Unhandled, `EffectUncertain` completes the attempt `failed` and non-retryable:
   another attempt would meet the same uncertainty.
5. The agent adapters (`journaledTools`, `journaled_tools`, `JournaledMCPServer`)
   catch it and return a tool result that tells the model the action may already
   have happened (`onUncertain` / `on_uncertain` override it).

Where the uncertainty cannot reach the code (attempts or deadline exhausted, an old
SDK reporting `unresolved_effect`), `surface` fails the step, unless the
registration asks to suspend an effect class (`billable: :suspend` or
`uncertain: :suspend`), which wins.

Hosts keep the stricter behaviour per operation: `on_unresolved: :suspend` for
effects a person must settle, `uncertain: :suspend` to suspend as soon as a worker is
lost, `on_unresolved: :fail` to fail without involving the code.

## Delivery slices

1. **R1:** `recovery.billable` (default `:retry`), registration validation and
   contract pinning, idempotency keys in the engine reply and the Elixir, JavaScript
   and Python SDKs, and the AI adapter. Tests: a worker lost during a model call
   completes on the next attempt; `billable: :suspend` keeps the old behaviour.
2. **R2:** `uncertain: :reconcile`, the `unknown` begin state and SDK reconcile
   functions, and `on_unresolved: :fail`.
3. **R3:** `on_unresolved: :surface` and the new defaults, the `uncertain` journal
   outcome, `EffectUncertain` in every SDK, and uncertain tool results in the agent
   adapters.

## Compatibility

R1 changes a default: runs whose model call was open when a worker died now retry
instead of suspending. Hosts that want the old behaviour declare
`recovery: %{billable: :suspend}`. Runs submitted before the change keep their pinned
contract only if their registration declared `recovery`; otherwise the new default
applies to them on recovery, which can only replace a suspension with a retry.

R3 changes two more defaults: an open uncertain mutation now goes to the next
attempt, and what nothing settles is returned to the code, or fails the step,
instead of suspending the run. Operations that must wait for a person register
`recovery: %{on_unresolved: :suspend}` (or `uncertain: :suspend` to keep the R2
behaviour exactly). Undeclared registrations get the new defaults on recovery,
including runs submitted before the change.
