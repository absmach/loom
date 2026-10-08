# S7 Atomic integration: delivery boundary and offline qualification

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Status:** S7a implemented; S7b product adapters and offline qualification added;
S7b acceptance and S7 remain open. Production routing and legacy deletion
are not authorized by this qualification.

## Scope and ownership

The first integration batch adds Atomic's durable service boundary and executes
Atomic-owned workflow definitions through a separate Loom service using recorded
operation results. It does not wrap Atomic's dispatcher or `Generation.Session`
inside a Loom operation. That would preserve two competing execution authorities.

Atomic keeps the product request in `orchestration_jobs`. New requests choose an
owner inside the acceptance transaction, before dispatch; a database trigger
rejects ownership changes. Existing requests default to `atomic`. A `loom` request
also commits its immutable profile/scope binding and exact submit command in that
transaction. Changing routing only affects future requests.

Atomic's legacy claim query, queued-cancellation retirement, dispatcher and orphan
reconciliation exclude Loom-owned requests. Cancellation remains an intent until
authoritative observations resolve the remote execution. Suspended or uncertain
Loom runs remain active product requests, rather than becoming falsely successful
or being handed back to Atomic's scheduler.

## Implemented contracts

- Independent `loom_client` JSON transport adapter hook, with rotating credentials,
  response decoding and unknown-outcome behavior preserved. Atomic uses Req with
  redirects and implicit retries disabled. SSE subscriptions retain their existing
  transport; Atomic's relay uses bounded JSON event pages.
- Atomic outbox delivery, stable command replay, submit binding, cancellation with
  reviewed revisions, and transactional monotonic event/snapshot projection.
  Definitive rejection is retained; a cancel revision conflict requires a newer
  observation before a replacement command is created.
- Product receiver: pending fence installation, activation, expiry, revocation
  tombstones and receipt deduplication. Product callbacks execute database writes
  and receipts in the same transaction, checking current permissions and cancel
  intent. A shared advisory lock prevents handover over a live legacy lease;
  pending/active Loom grants exclude new legacy leases. Receiver floors cannot
  move backwards or silently switch service/scope identity.
- Usage bridge: the host gateway's original call ID/receipt settles its previously
  reserved Loom call and appends the original provider measurement to Atomic's
  ledger. It reuses Atomic's provider-request deduplication key and exposes
  conflicting repeated measurements. Pricing and Stripe remain in Atomic. Missing
  quantities are not inferred; credit reservations are not implemented by this bridge.
- Atomic-owned versioned generation and publication definitions. Generation uses
  a native four-iteration generate/verify loop, no-progress limit and a dependent
  save-version operation. Publication checks precede publication. These definitions
  are currently qualified with recorded operations, not live production adapters.
- Offline operation adapter with no model, shell, Airlock or product-write callback.
  Missing recordings fail closed. Reports compare terminal status, attempts, usage,
  saved-version and publication outcomes against a retained reference observation.

## Reproduction and evidence

From Loom, with the sibling Atomic checkout and its dependencies available:

```sh
python3 scripts/check_atomic_shadow.py --output /tmp/atomic-shadow-qualification
```

The runner owns a disposable PostgreSQL container and creates **two databases**:
Atomic's fresh migration history and Loom's schema. A separate Loom VM hosts the
registry; Atomic consumes only the independent HTTP client/worker kit. The runner
uses isolated ports, temporary fixture credentials, retained logs and source hashes,
and cleans up its service, credentials and database container.

The included corpus is explicitly **synthetic contract evidence**. It covers first
verification, repair then verification, exhausted repairs, repeated candidates,
successful publication and rejected publication. It is not a captured production
corpus and does not measure semantic parity with the current live Atomic pipeline.
The report records this provenance. No shadow result becomes a production version,
public deployment or priced usage fact.

Additional tests cover request/outbox atomicity, routing rollback, exact replay after
lost submit/completion replies, cancellation before delivery, stale/foreign events,
legacy lease coexistence, stale writers, effect receipt conflicts, expiry, revocation,
usage deduplication, cross-tenant access denial and worker journal restart. An Atomic
request also crosses its actual outbox and remote workflow and returns through its
product projection without creating a legacy attempt, version or billing fact.

The [integration report](../../internal/qualification/s7/integration-report.json) passed **20
integration tests**, fresh migrations and cleanup. The [shadow report](../../internal/qualification/s7/shadow-report.json)
contains six matched synthetic scenarios, including actual operation evidence read
through the public attempt API. This exposed and fixed a generic Loom router bug:
percent-encoded path segments were not decoded, so generated loop step IDs could
not be inspected. The router now decodes each segment exactly once before access
checks; slash and literal-percent regression tests preserve scope isolation.

[Local checks](../../internal/qualification/s7/local-checks.json): independent client **6 passed**;
Loom HTTP/fleet/worker regression **29 passed, 8 PostgreSQL cases excluded**; Atomic
architecture boundaries passed. After rebasing onto Atomic `7e8ab769`, all **20**
integration tests and fresh migrations passed again. The Loom migration was moved
to `20261102090000` after the newly added upstream migrations.

Atomic's full precommit ran compilation, formatting, assets and all suites:
core **1,244/1,245** (7 excluded), billing **97**, controller **6**. The initial web
run passed **369/389** because several tests hard-code port 4002 while the check
used a temporary port; all **389** passed when rerun on port 4002. The remaining
core failure is the runtime smoke check (expects 502, receives 404), previously
reproduced on unchanged Atomic; that test file is unchanged upstream. This is not
a green precommit result. The local checks retain the earlier baseline evidence.

## S7b implementation checkpoint

Loom remains generic. Its Airlock adapter now supports a trusted host callback
inside a caller-owned session, in addition to a command plan. It owns callback
cancellation, deadline, renewal, session identity, durable completion and observed
cleanup. It contains no Atomic workflow, verification, account or publication rules.
The callback must persist its own product evidence before returning. Exceptions stop
the session and retain an unresolved execution; they do not authorize another call.

Atomic adds version-two generation/publication definitions and these adapters:

- `Generation.Session.generate_once/6` and `verify_once/5` expose the existing
  preparation and checks. Loom-owned execution bypasses recursive repair, provider
  retries, background snapshots/screenshots and legacy capacity claiming.
- Durable operation intents and scoped UUIDs bind each attempt to its accepted job,
  workflow version and tenant. Candidates, source references, verification output
  and results survive lost replies. Recovery inspects evidence and transactional
  product receipts; it never invokes generation again.
- Per-operation host workspaces prevent two attempts from sharing a mutable cache.
  The adapter installs/activates a resource fence, checks present authority, and
  revokes/releases it only after independently observed session cleanup.
- Verified checkpoint metadata and publication pointers commit behind the Atomic
  receiver with an effect receipt. Runtime release intents carry a stable order
  and expiry, and the controller rejects older or conflicting releases. Both
  legacy publication/rollback and Loom publication use that ordering. Command
  tombstones survive app deletion.
- The Atomic gateway uses a scoped operation UUID in its signed token and retains
  the remote claim separately. Explicit provider/model bounds, cumulative credit
  bounds, stable call admission, a receipt outbox and idempotent ledger delivery
  connect Loom accounting to Atomic pricing. Unknown quantities or cost keep their
  liability. Protected credit holds survive expiry and release only once usage
  has reached the pricing cursor. Plans, prices and Stripe remain Atomic-owned.

These are opt-in integration APIs. The production routing default is unchanged.
`Worker` requires a persistent journal, scoped client and an authoritative
`stopped/1` evidence implementation. The service must register version-two
operations and workflows. Paid generation refuses to run unless the durable
Atomic gateway and its attempt authorizer are configured. Operation completion's
zero base charge is separate from its individually reserved model calls; it is
not a substitute for missing provider usage.

### Evidence and acceptance limits

The separate-service harness now also runs the actual product no-change path
through generate, verify and save, persisting its assistant reply without creating
an Atomic execution attempt or a version. Additional tests exercise actual
verification failure extraction, workspace context isolation, committed-effect
recovery, gateway receipt replay/outage handling, unknown liability, protected
credit expiry and stale runtime releases. The Airlock suite is exercised against
Atomic's pinned `518a19c`, including callback failure and cancellation.

Retained [integration evidence](../../internal/qualification/s7b/integration-report.json)
passes **67 tests** (47 Atomic, 20 controller), fresh migrations and cleanup.
[Local checks](../../internal/qualification/s7b/local-checks.json) record **11 Airlock tests**
against Atomic's pinned revision. Atomic's full precommit passed compilation,
formatting, assets, 1,256/1,257 core tests, all 389 web tests, 98 controller tests
and 6 billing tests; architecture checks passed. The unchanged runtime smoke test
still expects HTTP 502 and receives 404, as recorded in S7a. Precommit is therefore
not green. The later unchanged-repair fix has its own regression in the final
67-test qualification; the full suite counts precede that last test.

### Recovery and deployment checkpoint — 2026-10-06

The next batch implements durable lease-command replay, atomic pre-start
abandonment, scoped receiver HMAC acknowledgements, and a persistent runtime
revocation barrier. The barrier also rejects delayed first-provision commands
and survives runtime purge. It gates command admission; it does not prove that
a provider has stopped an already in-flight external mutation.

Atomic now has reviewed unknown-usage resolution with retained original reports,
authenticated reviewer identity, evidence references and conflict checks. Resolution
uses the existing outbox and call identity; it never calls a provider again.
Exhausted-loop projection preserves the first reply and unverified verdict behind
the final receiver floor. Candidate drafts use fenced product writes. Garbage
collection retains source, build and conversation objects referenced by operation
evidence. OpenCode conversation checkpoints carry only the exported SQLite store
and WAL/SHM, with scope, digest, path and size checks; auth/config files are excluded.

Atomic pins both independent Loom packages to
`66d343c5b3bda485f389735c35877483b932fcf6`, retaining Airlock `518a19c`.
The harness defaults to those pins; `--local-client` explicitly selects sibling
packages. The Dockerfile fetches private dependencies with BuildKit SSH/known-host
mounts and creates a writable state directory for its non-root runtime user.
The image builds without sibling checkouts; release contents and state permissions
are smoke-tested. The earlier HTTP-502 test failure was caused by an uncontrolled
ambient shim port; its test now reserves an unused port. An unrelated invitation
assertion now waits for LiveView's asynchronous refresh.

[Retained recovery qualification](../../internal/qualification/s7b-recovery/integration-report.json)
passes **79 tests** (57 Atomic, 22 controller), fresh migrations and cleanup.
[Local/deployment checks](../../internal/qualification/s7b-recovery/local-checks.json) record a
green full precommit: **1,268 core, 389 web, 100 controller and 6 billing tests**
(8 excluded core cases), architecture checks, the pinned image digest, release
smoke and all migrations run from the production image against an empty database.

This is **not full S7b acceptance**. Three external qualification gates remain:

1. Run real generated-code/browser/publication parity from sanitized legacy
   histories, including resumed conversations and preview/cache behavior. The
   existing real CLI stream fixtures lack corresponding workspace, input and tool
   histories. Synthetic operation fixtures and byte-level store transfer tests
   cannot substitute for that corpus.
2. Qualify the deployment's authoritative sandbox-stop observer, ambiguous creation
   handling and paused external writers. The fixture runner is process-free. SQL
   receiver signatures and controller command barriers are not provider cleanup
   evidence; the non-lease fixture policy remains permissive.
3. Qualify actual provider/model bounds and cost evidence, reviewed unknown-call
   settlement and pricing-cursor release across process restarts. Ambiguous calls
   without a service reservation or provider evidence retain liability.

See Atomic's `docs/loom-integration.md` for deployment key configuration, reviewer
authorization and the container build command. Production routing and S7c legacy
removal remain gated on the evidence above.

### Operation recovery qualification continuation — 2026-10-06

The [next qualification record](../../internal/qualification/s7b-operations/README.md) adds
prepared-session cleanup after ambiguous provisioning, interrupted-callback
recovery, and cancellation between sandbox creation and runtime binding.
The matching Airlock Kubernetes change retains terminal Pods as session identity
tombstones and derives stop receipts from complete container termination records.
It preserves network policy until observed termination. Its live-cluster probe
remains unrun; namespace retirement is required before removing evidence Pods.

Atomic now rejects mismatched receipt models and incomplete model-bound policies.
The accounting fixture uses the actual billing adapter and public Loom service
across four fresh Atomic VMs, a service outage and restart. Unknown usage keeps
its hold; reviewed resolution persists during the outage; receipt delivery settles
once, and credits release only after pricing catches up. Provider receipts and
cleanup in this fixture remain synthetic.

Retained results: **82 cross-service tests**, **44 adapter/provider regressions**,
**14 provider ownership tests**, **4 corpus validation tests**, and a green Atomic
precommit (**1,277 core, 389 web, 100 controller, 6 billing; 2 core exclusions**).
The corpus tool validates complete artifact references and their integrity; it
does not execute parity or certify provenance. Real histories, target-provider
cleanup and real cost evidence remain the three acceptance gates above. The new
Loom/Airlock changes require coordinated publication and package pinning before
deployment; no production routing or legacy deletion is enabled.

The remaining acceptance work below is retained as the original S7b checklist.

## S7b acceptance checklist

Repository inspection found generation preparation, provider retry, verification,
repair, sandbox ownership and product finishing coupled inside the roughly
2,900-line `Atomic.Generation.Session`. Its real path must be extracted, preserving
existing callers while the migration gate remains closed:

1. Extract one generate operation and one verify operation. Return persisted
   candidate/evidence references between them. Disable Atomic's recursive repair,
   provider retry scheduling and pool ownership for Loom-owned execution; Loom
   alone decides retries and bounded repairs. Keep Atomic's verification rules,
   no-change/plan semantics, saved drafts and first-reply behavior.
2. Integrate the qualified Airlock runtime/gateway contract. Atomic currently pins
   Airlock `518a19c` after the upstream rebase; Loom's prior S6 qualification used
   `3dce2ee`. Align and qualify
   the actual combination deliberately. Prove authoritative gateway checks, stable
   call reservations/capture, credit holds and exactly-once pricing across restarts.
3. Bind filesystem workspace fencing to the receiver barrier, including paused
   legacy workers, preview lending and observed session cleanup. The SQL receiver
   alone is not proof that a process stopped mutating a shared workspace.
4. Connect verified checkpoints and publication promotion to fenced product
   receipts, preserving Atomic's version/source/access checks, manager revocation,
   immutable artifacts and the transactional public-pointer preconditions.
5. Capture sanitized fixtures from the actual old pipeline and replay both paths.
   Preserve input, model/tool results and verification provenance; never invoke a
   paid provider or perform a second live write for comparison. Qualify service
   restart during active work, revocation, stale publication and accounting/cleanup
   through the actual operations, not only the boundary fixtures.
6. Replace the local sibling client dependency with a published/pinned revision
   containing the adapter hook and qualify Atomic's deployable release packaging.

## S7c: selected traffic, drain and deletion — still required

The [S7c readiness implementation](s7c-readiness.md) now provides append-only
isolated cohort controls, immutable accepted bindings, rollback of new routing,
account drain observations, a caller audit and restart drills. Coordinated release
packaging pins the published Loom/Airlock recovery revisions. Version-two isolated
cohorts now include native publication rollback and durable version restore, with
receipt recovery, runtime reconciliation and refresh-safe UI status. Restored
preview reconnect now uses immutable source and a separate session workspace,
without a legacy lease. The unused synchronous restore compatibility API is
removed. This prepares the migration; it does not satisfy the external S7b gates or authorize production
cutover and legacy deletion.

After S7b acceptance, enable a reviewed cohort of new requests. Persist their owner
and profile permanently; rollback changes new routing only. Observe and settle all
in-flight effects, cleanup and accounting before retiring any owner. Migrate every
caller of shared orchestration (including publication/restore interactions), then
remove the replaced dispatcher, reconciler and execution paths. Preserve the
single-owner service and managed-workspace operating limits until separately
qualified. W19 agent-authoring tooling remains after infrastructure migration.

## Executable boundary replay checkpoint

The [parity pipeline](atomic-parity.md) adds sanitized capture packaging, ordered
OpenCode/verification replay, source and effect comparisons, conversation recovery
after worker restart, and hash-bound reports. It complements the original pure
shadow outcome adapter. The supplied corpus remains synthetic; reviewed real
histories and provider evidence remain required. Its first runs identified and
fixed backend-name inconsistencies that prevented Loom from checkpointing/resuming
OpenCode conversations. Those runs also exposed a queued-cancellation difference:
legacy retired locally while an unclaimed Loom operation remained suspended.

## Cancellation and drain recovery checkpoint

The [cancellation slice](atomic-cancellation.md) closes that difference using
durable no-start proof, then extends started-operation recovery through worker
restart, authoritative cleanup, exact-attempt reconciliation and explicit workflow
retirement. A suspended workflow can be cancelled after service restart without
resuming execution. Atomic rejects late product/failure writes and retains
provider-call reservations until their original usage receipts settle.

The [qualification evidence](../../internal/qualification/s7-cancellation/README.md) includes
the nine-case parity corpus, provisioning/running cancellation recovery, duplicate
completion and late usage checks, final local drain and coordinated release checks.
Cleanup providers and receipts are synthetic; the external S7b acceptance gates
and production/legacy-retirement boundaries remain open.
