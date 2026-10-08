# Bounded repairs and host progress evidence

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: implemented D3 checkpoint, 2026-09-18. Operation steps in a fixed DAG can
opt into a persisted repair policy. Loom admits only repairs authorized against
current host evidence, counts every admitted attempt across recovery, and stops
repeated candidates or unchanged progress. The host defines what a candidate and
progress mean; the engine compares opaque fingerprints. No graph expansion,
automatic repair planner or interpretation of model output is introduced.

## Declared policy and evidence

An operation step may include:

```elixir
repair: %{
  group_id: "draft-repair",
  evidence_step: "review-1",
  max_repairs: 3,
  max_no_progress: 1
}
```

`evidence_step` must name a directly declared operation dependency. Steps in one
repair group must form a serial dependency chain and share the same limits.
`max_repairs` is 0–32, and `max_no_progress` is 1–32. Groups are independent within a
workflow. Graph/attempt limits and the original deadline continue to apply. The
policy is pinned in the persisted workflow definition and its policy version.
Hosts authorize the permitted definition at submission; the engine does not impose
a repair guard on every registered operation. An untrusted caller must not be able
to remove a product's guard by submitting a different graph under the same authority.

The latest completed attempt of the source dependency supplies a correlated result
with `receipt_ref` and optional typed `progress`:

```elixir
progress: %{
  candidate_digest: candidate_sha256,
  progress_digest: progress_sha256,
  decision: :repair # or :satisfied
}
```

Both fingerprints are 64-character lowercase hexadecimal digests. Hosts must hash
stable, meaningful domain evidence; timestamps, random IDs or changing error prose
are poor progress metrics. Absence, stale identity, a non-completed source or a
missing receipt prevents repair. A structurally valid result alone is insufficient.

The separate host `:repair` authorization receives the original workflow context
and a resource containing `workflow_id`, `step_id`, `policy`, `definition`, and
`evidence: %{envelope: original_source_envelope, result: original_source_result}`.
It must verify the exact receipt, domain assessment and current authority. This is
checked before admission, before intent and immediately before execute/remote-submit
invocation. Ordinary execute/submit permissions remain necessary. No host callback
runs inside a retryable storage transaction.

The transaction re-reads the source and compares its exact result digest to the
reviewed evidence, then checks the current deadline and durable group history.
A change during authorization cannot silently substitute a different observation.
The dispatched envelope's optional private `repair` proof contains the group,
evidence attempt ID, fingerprints and source receipt. Hosts may use that proof at
their effect boundary; Loom does not provide atomicity with arbitrary external writes.

## Admission and progress rules

For `decision: :repair`, checks run in this order:

1. The number of persisted repair admissions must be below `max_repairs`.
2. A candidate previously used by another logical repair step in this group is
   rejected, including cycles such as A → B → A.
3. Equal progress fingerprints on consecutive logical repair observations increase
   the unchanged-assessment count. A different fingerprint resets it to zero. The
   next repair is blocked when that count reaches `max_no_progress`.

The first observation starts at zero; it has no previous repair observation to
compare. A technical retry of the same logical repair retains that observation's
progress count instead of treating it as a newly assessed candidate, but consumes
another repair admission. It still needs the existing verified retry-safe evidence,
separate retry authority and fresh capacity/budget admission. Unknown effects never
become repairable through a progress fingerprint.

The repair ordinal is committed with the attempt, capacity/budget admission and
event. Denied capacity/budget and interrupted never-dispatched admissions remain
counted, just like ordinary attempt limits; restart does not replenish them. Old
charges or unknown usage remain accounted for. A pre-admission guard denial creates
no execution attempt and fails the step with its reason. Dependent work stops under
the normal workflow lifecycle. There is no operator override or implicit reschedule.

For `decision: :satisfied`, fresh verified authority permits an atomic completion
of this repair step with the source step's exact output. There is no executor call,
new attempt or reservation, and no repair-count increment. This works even when the
repair limit is exhausted, because no repair is performed. It does not approve a
downstream gate. Ordinary downstream steps and exact host approval requirements
remain in the declared graph. Satisfied steps and their provenance survive recovery.

## Evidence and recovery

`step.repair` projects the group/policy, evidence step, decision status, counts,
reason and available fingerprints. An admitted attempt has its own `attempt.repair`
projection. Unknown/unassessed progress counts are null rather than invented zeros.
Private source receipts and authority references stay out of snapshots/evidence.
`repair_blocked` and `repair_satisfied` events record the durable step outcome.
Admitted attempts retain their ordinal and source binding in their persisted record.

The dashboard explains repeated candidates, no progress, exhausted limits or missing
authority/evidence, and links to the source step. Satisfied steps explain why no
attempt exists. The fingerprint disclosure keeps browser state during live refresh.

Normal restart suspends interrupted work. Explicit inspection and continuation can
recover a completed source, but the next repair still sees the original admission
history and current policy. A consumed receipt starts no extra work. The existing
[delayed retry](delayed-retry.md) can schedule a verified technical retry of a repair
attempt; it does not schedule a new repair round or alter its inputs. Whole-database
backup rules still apply. Standalone import, fleet history retention and production
external delivery/fencing remain separate D3 work.

## Product integrations and qualification

Loom Code uses workflow, policy and operation version **2** for these semantics.
Rounds after the first code/validate/review cycle declare one serial repair group,
with `max_repairs = max_rounds - 1` and `max_no_progress = 1`. Signed review results
fingerprint the validated Git tree as the candidate and the validation pass/fail
vector plus approval as progress. This is a deliberately conservative metric, not
a claim to understand semantic improvement. Repeated trees or unchanged test/approval
outcomes stop another agent call. Approved output skips the next code operation;
subsequent validation/review operations already pass approved state through. The
host still approves the exact publication candidate, and direct SDK submissions
cannot remove the canonical repair guards. Version-1 runs remain readable; this
checkpoint does not migrate their registrations or permit reinterpretation as v2.

A non-coding dashboard fixture demonstrates a repeated draft, changing drafts with
unchanged progress, and a satisfied draft. Native tests cover ETS/Mnesia, limits,
cycles, progress recovery, missing/forged evidence, fresh authority, evidence/deadline
changes during authorization, invocation revocation, budget denial, technical retries
and Mnesia reopen. `python3 scripts/check_host_repair.py` runs three VMs with two
abrupt exits, preserving one admitted repair and verified usage, inspecting the
interrupted source, and blocking a repeated candidate after explicit continuation.
No provider/LLM API calls are required.
