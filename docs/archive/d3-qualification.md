# D3 qualification and supported recovery profile

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

Status: **D3 complete for the supported profile below**, 2026-09-18. All 26 stages
of the combined qualification passed on one source candidate. This document is the
D3 closure record and explicit boundary for the fixed-DAG embedded engine. It does
not declare a public package release or qualify every deployment topology.

## Final candidate evidence

Base revision: `d7ed1b101e7a68794fc419853e476b46d521a031`; the commit containing this
record adds the qualification fixtures/runner and documentation. The runner verified
this non-Markdown source fingerprint before and after the entire matrix:

```text
49bc1969914c4687dda12d497fb0a8a90d469d4a09d9909b5c38ab5c15349045
```

Evidence directory: `/tmp/loom-d3-release-lhn_rkxm`; machine-readable manifest:
`report.json`. Native **148**, SDK **22**, Loom Code **30**, dashboard **16**, remote
host **9**, budget-enabled dashboard host **39**, retention host scenario **1**:
**265 suite tests passed**, plus both isolated SDK consumer fixtures. Six multi-VM
host scenarios, both package checks, the Loom Code release build and Chromium
**149.0.7827.55** passed. Fresh-source xref reported 122 unused public exports and
no undefined calls; architecture checks reported 46 engine/12 product modules.
The manifest records every command, result and log; browser screenshots are retained
alongside it. No LLM providers were called and preview ports 4105/4106 were untouched.

## Supported profile

- Linux, Elixir 1.20.2 and Erlang/OTP 29 are the measured release-check environment.
  The package minimum versions are not a claim that every supported compiler/runtime
  combination has passed this matrix.
- One active owner per instance namespace on a single local Mnesia node. Scoped
  records, counters, schema markers, intents, state, events and command outcomes
  use the transactional store and durable acknowledgment barrier. Independent
  instances can share its scoped tables. ETS supplies ephemeral semantics only.
- Version-1 fixed DAGs of registered operations and host-authorized gates. Explicit
  reconciliation, cancellation, continuation, retry, one-off delayed retry and
  fixed-DAG repair guards retain original deadlines and cumulative admission limits.
  Unknown external outcomes never justify blind replay or success.
- Durable integer microunit reservations, verified usage and separately authorized
  corrections. Unknown usage remains reserved; original settlement evidence and
  correction history survive replay, restart and the qualified restore profile.
- Host transactional Mnesia effect/receipt/fence helpers and bounded sender outbox.
  Authenticated loopback sender/receiver integration is qualified for the example's
  pinned receiver identity, shared key and Mnesia mutation boundary. Arbitrary
  external effects require the host's own equivalent evidence/fencing boundary.
- Quiescent full-node Mnesia backup restored into a fresh directory with the same
  node identity and complete host evidence inventory. Supported generic standalone
  import has its own offline preconditions. Neither provides live rollback recovery.
- Optional per-workflow event windows with durable floors, explicit cursor expiry,
  archived command audit and retained receipts. SDK/UI recovery never implies that
  an expired transcript is complete. No accounting or recovery state is deleted by
  event pruning.

## Completion gates and evidence

| D3 gate | Evidence in the combined qualification |
| --- | --- |
| Atomic outcomes | Native ETS/Mnesia conditional-commit races, failure injection, intent-before-dispatch barrier and ordered state/event commits |
| Acknowledged crash durability | Native abrupt-VM fixtures, SDK release boots, host restart/retry/repair checks and Loom Code SIGKILL recovery |
| Exact authority and decisions | Native/SDK policy revocation, scope isolation, forged/misbound receipt rejection, gate races and LiveView/browser action checks |
| Truthful asynchronous effects | Inspect/cancel/submit tests, surviving remote worker, lost/duplicate messages, pre-acceptance fences and authenticated host integration |
| Persistent limits/accounting | Concurrent reservations, unknown holds, usage settlement/corrections, explicit/delayed retry and fixed-DAG repair checks |
| Upgrade compatibility | Restart matrix below, future protocol rejection, retained definitions, scoped schema migration/future-schema refusal and current-policy checks |
| Retention and restore | Transactional pruning rollback, cursor/read races, archived approval/correction audit, receipt replay, full restore and restored accounting/event floors |
| Operator recovery | Desktop/mobile/keyboard Chromium scenarios, reconnect, confirmations, suspended evidence, budget checks and LiveView history recovery |
| Packaging | Fresh-source xref, path/pinned-Git SDK consumers, source-free dashboard assets, two Mnesia release boots and Loom Code release build |

The reusable entry point is:

```sh
python3 scripts/check_d3_release.py
```

It runs the suites, six multi-VM host scenarios, both package checks, the product
release build and Chromium sequentially. It uses disposable databases and an
ephemeral browser-server port; it does not contact existing preview servers, invoke
LLM providers, commit or push. Hex dependency resolution may use cache/network.
An optional `--output /new/path` chooses a fresh evidence directory. Per-step logs,
browser screenshots and `report.json` retain outcomes and timings. The report records
the base commit and a SHA-256 fingerprint of tracked/untracked non-Markdown candidate
files under apps/packages/examples/scripts plus Rebar configuration. It rejects
source changes during the run; subsequent documentation of results is allowed.
Fresh xref permits the documented unused-public-export warnings and rejects undefined
calls. Fixture databases are not release artifacts.

If Playwright's expected headless-shell build is absent, select an installed Chromium
executable explicitly: `CHROMIUM_PATH=/path/to/chrome python3 scripts/check_d3_release.py`.
The selected browser must pass the same scenarios; a missing executable is an
environment failure, not a skipped browser gate. The matrix stops on failures and
retains the failed report for diagnosis.

## Compatibility audit

| Change | Supported behavior |
| --- | --- |
| Existing definition or policy version | Stored definition, version identifiers, gate evidence and deadlines remain unchanged. A new submission cannot rewrite an existing command identity |
| Removed operation or changed operation version | Inspection cannot find the original binding; continuation rejects the changed contract and leaves the run suspended |
| Changed adapter module, effect class or dispatch mode | Exact attempt inspection and continuation reject incompatible bindings before invocation |
| Changed reservation binding or enabled/disabled budgeting | Continuation rejects the changed contract. Inspection of the original effect can still recover evidence under a compatible adapter and current policy |
| Changed policy module | Continuation rejects the changed contract even when the replacement policy grants access |
| Revoked authority with unchanged module | Compatible structure does not grant permission; current policy still denies protected actions and receipt replay |
| Future/missing adapter protocol or future envelope schema | Inspection refuses unsupported/incompatible evidence without invoking the adapter |
| Scoped storage version zero or future version | Qualified zero-to-one migration takes a backup and preserves records/counters; unsupported future schema refuses to open without reset |
| Changed event history configuration | Only new workflows use it; existing windows and floors remain pinned across restart/restore |
| Return to compatible registration | The run can proceed only through a fresh authorized continuation; original completed attempts are not repeated |

Registration/version identifiers are host contracts, not hashes of executable code.
Loom does not detect a changed implementation, endpoint, credentials or semantic
options hidden behind the same module/name/version. Hosts must retain compatible
handlers for old operation versions, assign new versions to semantic changes and
reject unsupported stored definition/policy versions in their policy. Pinning a
policy identifier never freezes authorization: authority must be resolved currently.
Do not hot-replace live adapter semantics and assume this restart matrix covers it.
There is no live workflow-definition migration API. Incompatible work stays suspended
until compatible handlers are restored or a separately qualified migration exists.

## Retention, clock and restore rules

Commands, submission identities, effect receipts, fences, budget charges and unknown
reservations have no expiry in this profile. Bounded host ledgers reject new entries
at capacity instead of evicting evidence. Versioned query events may expire; command
audit is copied into its durable receipt before pruning. Full backups must include
those receipts, event floors, schema/counters, accounting and matching host tables.
Do not delete completed workflows or attempt records to replenish budget or reclaim
command IDs. Artifacts and host authority evidence have host-owned lifetimes.

Absolute Unix deadlines and retry times survive restart. Hosts own a trustworthy
clock and must account for clock corrections; arbitrary clock rollback/skew is not
qualified. Event retention is count-based and does not depend on wall-clock expiry.

The [restore procedure](design/backup-restore.md) requires admission closed and
scheduled-retry authority disabled while validating a recovery point. Post-backup
external effects and commands must be accounted for independently before reopening.
There is no external recovery epoch that makes an old backup current. Numeric event
cursors must be discarded after rollback restore; an ahead-cursor error cannot detect
every stale cursor once new events reuse a restored revision range. Missing usage
and missing remote evidence stay unknown. Local process death does not prove remote
cleanup, and Mnesia VM-restart tests do not establish power-loss or cluster guarantees.

## Explicitly deferred profiles

These do not block D3 closure for the supported profile above:

- Production Internet transport, TLS/identity/key lifecycle, distributed ownership,
  high availability, Kubernetes placement and cross-store external effect guarantees.
- Online/partial restore, node renaming, stale-backup replay safety, historical
  accounting backfill and coding/product-specific record conversion.
- Workflow/payload archival or deletion, receipt/tombstone expiry, time-based/fleet
  retention, storage indexes and measured fleet throughput. D4 starts aggregate
  observability and measurement; lifecycle deletion needs its own recovery contract.
- Dynamic graph repair/expansion, in-place workflow migration, interactive question
  nodes, recurring schedules and bulk operations. Existing fixed-DAG gates and
  explicitly authorized one-off retry schedules remain in scope.
- Live provider quality/price qualification. D3 uses deterministic fixtures; the
  earlier Codex CLI account qualification remains separate and makes no API calls.

The milestone exit is D4: authorized aggregate queries and fleet/history views,
with explicit time ranges, missing/stale-data semantics and measured query costs.
