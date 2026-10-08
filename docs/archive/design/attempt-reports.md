# Retained host attempt reports

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

The deployer supplies generic evidence through `Loom.report_attempt/3` (native
`loom_control:report_attempt/3`). This extends the worker-only measurement callback
with durable model/source identities and authorized late reports or corrections.
No agent integration, provider parser, model request or Airlock dependency is added.

## Command and authority

```elixir
command = %{
  schema_version: 1,
  workflow_id: workflow_id,
  step_id: "draft",
  attempt_id: attempt_id,
  command_id: "deployer-report-1",
  expected_revision: 0,
  reason: "Final report received after execution",
  attribution: %{
    status: :reported,
    identities: [%{kind: "model", name: "reported-model", source: "deployer"}]
  },
  measurements: %{
    schema_version: 1,
    status: :reported,
    counters: [%{name: "input_tokens", unit: "tokens", value: 20}]
  }
}
{:ok, %{revision: 1}} = Loom.report_attempt(instance, context, command)
```

A trusted host builds the context. Current `:report_attempt` authority is required,
separately from worker reporting, workflow reads, execution and financial settlement.
Policy receives `%{command: command, attempt: public_attempt_evidence}`; resolve the
producer's current rights to this exact target. Authorization runs outside retryable
transactions, including on replay. The write transaction rechecks scope and exact
workflow/step/attempt ownership. Missing, foreign or deleted attempts fail closed.

Reports may arrive while work is running or after completion, failure, cancellation
or supersession. They do not change execution outcomes, resume work, release capacity,
settle charges or revise workflow command revisions. The attempt report has its own
revision. These remain unverified host observations, not independently verified
provider identities or invoices. Hosts must sanitize identities and audit reasons
before submission; the rolling activity redactor is not invoked for these fields.

## Replacement, concurrency and audit

At least one of `measurements` and `attribution` is required. Supplied fields replace
the effective field; omitted fields retain their value. Measurements are an absolute
whole-attempt snapshot, never deltas. Replacing the counter list also removes omitted
counters, which then become unknown. Explicit zero is valid. Status `:unknown` or
`:not_applicable` requires an empty list. Counter names/units and integer bounds are
unchanged from the [measurement contract](attempt-measurements.md).

Attribution has `:reported`, `:unknown` or `:not_applicable` status. Reported requires
1–8 distinct identity objects; the other statuses require none. Each identity has a
1–64 character generic `kind` (the metric-name alphabet), a nonblank UTF-8 `name` of
at most 160 bytes and optional `source` of at most 160 bytes. For example, a host can
use `kind: "model"` or `kind: "agent"`. There is no native provider/model registry.
The identities apply to the attempt; this contract does not allocate counters per
model or prove that a producer's list is complete. Missing legacy attribution stays
unknown and is never reconstructed from configuration or earlier activity.

Each successful command increments the report revision exactly once. Concurrent
commands with the same expected revision cannot both succeed. Stale writers receive
`stale_revision` and must read the current report before deciding whether to submit
a new command. Replaying an identical command returns its original revision and
digest with `duplicate: true`, even after later corrections; changed contents under
the same ID return `command_conflict`. Counter and identity order are normalized.
Command IDs are scoped to the retained exact attempt, not globally across workflows.

`Loom.attempt/5` returns effective `measurements` and an `attempt_report` containing
`revision`, current attribution, the initial measurement baseline, and ordered
`history`. Each revision records actor ID, command ID, fingerprint, host reason,
recording time and submitted changes. Numeric changes also retain the preceding
effective measurements. Sensitive authority references are excluded. The old worker
report remains in storage. Once a host explicitly replaces measurements, worker
callbacks return `report_revision_required`; attribution-only commands do not disable
normal worker reporting. A host correction can resolve a legacy sticky conflict.

A command is at most 8192 encoded JSON bytes, with a nonblank reason of at most 512
UTF-8 bytes. At most **32 revisions per attempt** are retained. Further new commands
fail with `report_limit_exceeded`; old valid replays still work. Nothing silently
prunes the audit or idempotency receipts. This is a bounded retained-evidence profile,
not an unbounded event-sourcing or compliance archive.

## Storage, totals and restore

The ledger lives in the attempt's existing activity row outside its rolling entries.
Exhausting the 1024-event capture allowance or pruning to 64 retained entries does
not remove it. Capture may be disabled entirely. Existing workflow sums read only
one effective measurement snapshot per retained attempt, so corrections cannot
add a second copy. Every retained attempt still contributes coverage, including
failed, superseded and uncertain work; unknown/pending coverage remains explicit.

Mnesia uses **store schema 9** to prevent older binaries from ignoring effective
corrections. Stop older writers before upgrading. Opening a nonempty schema-4–8
namespace preserves a `loom-before-schema-9-*.backup` before advancing its marker;
earlier supported schemas follow their migration chain. There are no new physical
tables or record layouts. Existing indexes, schedules, budgets and reports survive.
Older binaries reject schema 9. Downgrade requires coordinated restoration of a
compatible backup, not editing the schema marker. ETS remains ephemeral.

Full backup/restore and abrupt restart retain current identities, numeric values,
revision history and duplicate receipts at that recovery point. Commands newer than
the backup are not promised recoverable. Deleting the whole activity row deletes
its reports; deleting attempts changes the retained cohort and expires exact-target
report submission/replay. There is no new attempt-deletion/archive service or receipt
expiry timer. Hosts must preserve coherent attempts, reports and receipts together.
See [backup/restore](backup-restore.md) and [artifact lifecycle](artifact-availability.md).

## Dashboard and how to test

Run the example host, open `/loom`, and click **Start a sample run** once. After it
reaches the approval gate, select **draft**:

1. **Retained attribution** lists two synthetic model identities from the sample deployer.
2. Expand **Report history**: the host supplies attribution after completion, then
   corrects 123 input tokens to 125 with the reason “two delayed input tokens”.
3. **Retained token report** and **Workflow token usage** show 125. The earlier rolling
   activity still records 123; it is historical evidence, not a second usage charge.
4. Leave history open through refresh, reconnect and inspect on a narrow screen.
   The history persists; switching attempts or losing read authority removes it.

The sample is local and deterministic. It starts only on the explicit manual action;
no recurring schedule or paid LLM request is involved. Existing preview runs are not
backfilled. Production deployers use the same SDK command with their own data.

Native tests cover ETS/Mnesia races, conflicting/stale replay, bounds, scope,
revocation, rolling pruning, disabled capture and restart. Host tests cover escaped
arbitrary labels, corrected totals, reconnect and current authority. Full qualification
adds multi-VM backup/restore and browser keyboard/mobile checks:

```sh
CHROMIUM_PATH=/path/to/chrome \
python3 scripts/check_d3_release.py --output /tmp/loom-d6-reports-check
```
