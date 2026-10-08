# Recorded evaluation provenance

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

This D6 slice extends the shared product inspection contract with optional
provenance on check panels. It records which evaluator produced an outcome, its
version, the subject fingerprint, originating attempt and timestamp. Coding and
non-coding hosts use the same escaped dashboard component. Native schemas, gates,
authorization rules and operation versions are unchanged.

## Host contract

An existing `kind: :checks` panel may include `provenance: nil` or this exact map:

```elixir
%{
  evaluator: "Demo content check",
  version: "1",
  subject_label: "Draft text SHA-256",
  subject_digest: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
  source_attempt_id: "original-attempt",
  recorded_at_unix_ms: 1_700_000_000_000
}
```

Evaluator, version and subject label are nonblank UTF-8 strings of at most 160 bytes.
Source attempt IDs are nonblank UTF-8, at most 256 bytes. Digests must be lowercase
40- or 64-character hex strings; the label identifies what was fingerprinted.
Timestamps are integer Unix milliseconds from 0 through 253402300799999 (year 9999).
The optional [environment inventory](evaluation-environment.md) records bounded
runtime/tool/dependency/image versions and whether the host observed or declared
them. Missing required fields, unrecognized keys, bad encodings and invalid values
reject the report.
The existing six-panel, twenty-row and 32 KiB aggregate limits still apply.

Omitted/nil provenance is valid for legacy hosts and displays Unknown. Inspection
must not fill missing metadata with the current evaluator configuration, current
attempt or inspection time. A source attempt identifier is a host assertion, not
an automatically trusted navigation link or independent lookup of another record.
The outer report remains bound to the currently authorized selected attempt; hosts
own access to the product evidence they supply. Current native access is rechecked
after the callback, and revocation or target changes clear old content.

Each check panel has a collapsed **Evaluation details** disclosure. It preserves
open/closed state through polling, uses attempt/panel identity and resets on a
different attempt. Labels and values are escaped, long fingerprints wrap, and
timestamps display in UTC. A passed evaluation does not grant workflow approval.
These records are neither signed attestations nor a separate audit archive.

## Coding evidence

The validation operation records provenance with its existing output. The evaluator
is `Loom Code validation`; its version is SHA-256 over the deterministic Erlang
encoding of `{:validation_v1, configured_checks}`. This identifies the ordered
configured executable/argument pairs and rule version without displaying commands.
It does not establish installed tool versions, dependency versions or environment
identity. A separate [recorded environment inventory](evaluation-environment.md)
now supplies partial execution-time observations without changing that fingerprint.

The subject is the Git tree recorded **after** validation, matching the existing
operation's behavior. Checks may themselves change files; the metadata does not
claim that every check observed an identical tree throughout execution. The recorded
source attempt and timestamp are created once after the checks and tree capture.
Candidate/review handoff and carried-forward approved work preserve them. A repair
that runs validation again produces a new record. Inspection rejects a record whose
subject fingerprint differs from the output tree. Native exact-attempt reads and
immutable Git extraction remain as before; inspecting never reruns checks.

Old validation results remain readable with unknown provenance. The existing Code
result receipt also binds the new output bytes; there is no new signature mechanism
or store migration. Provenance follows the output's ordinary retention/omission rules.

## Non-coding fixture

New demo drafts record the content-present result and `Demo content check`, version
1, during execution. The subject is SHA-256 over the UTF-8 draft text only, excluding
its title/version. Review carries this record forward and separately records
`Demo reviewer`, version 1, with its own source attempt/time for the same draft.
The reviewer remains deterministic; editorial quality stays Unknown.

The host refuses to attach a supplied evaluation to changed draft text. Legacy
outputs retain their existing content-presence projection and recorded review
outcome, with unknown provenance. No old records are rewritten on read. External
effect fixtures without these local evaluation records remain unknown.

## Testing and remaining scope

At the dashboard, manually **Start a sample run → draft → Product evidence → Draft
evaluation → Evaluation details**. Check the evaluator, version, fingerprint, source
attempt and time. Refresh: values stay fixed and the disclosure stays open. Select
`review`: its inherited draft check keeps the draft attempt, while **Recorded review
→ Evaluation details** identifies the reviewer attempt. Existing runs created before
this slice show Unknown. Keep recurring schedules paused.

Tests cover exact schema bounds, escaping, legacy unknowns, repair/candidate handoff,
candidate mismatch, passive reads, authorization cleanup, and exact metadata through
full backup/restore and abrupt reopen. The independent Code consumer checks both
Codex and Claude fixtures through the same renderer. Browser checks cover keyboard
disclosure persistence, attempt selection and mobile layout. No live models are used.

[Recorded evaluation comparison](evaluation-comparison.md) now builds on this contract.
Deployers supply evaluator and environment evidence through these generic contracts.
Provider integrations are outside the dashboard's completion gate; see the
[current D6 scope](dashboard-roadmap.md#d6--agent-operations-and-product-extensions)
for the closed profile and separately scoped future extensions.
