# Operating a single-owner Loom service

For automatic coordinator failover, use the opt-in
[HA host](high-availability.md). The runbook below still governs drain, recovery,
credentials and schema upgrades; stop every candidate before an administrative
restore or incompatible upgrade.

Loom's service profile uses one coordinator owner per instance, PostgreSQL schema
15 and independent application/worker credentials. Schema migrations are an explicit
administrative deployment step. The runtime never migrates or silently takes over a
lost owner. Use this runbook for operational settlement, retirement and service controls.
[Storage lifecycle](storage-lifecycle.md) owns archive/restore contracts;
[Operations](operations.md) owns deployment inventory and database backup procedures.

## Deploy, drain and upgrade

1. Build the host release with the matching `loom_server`/`loom_elixir` revision.
   Engine-independent applications and workers consume `loom_client` over v1 HTTP.
2. With an operator credential, read `Loom.Client.Lifecycle.service_status(client, %{})`
   and submit `service_configure` with a stable `command_id`, reviewed
   `expected_revision` and `state: "draining"`. New root submissions fail with
   `service_draining`. Existing runs, already accepted submission replays and native
   child workflows can finish. Drain does not forcibly cancel work or settle unknown usage.
3. Inspect held attempts, attention, worker inventory and runtime sessions. Resolve
   remaining effects using the normal reconciliation protocol. Stop the old owner.
4. Back up the engine and archive manifests. Migrate the engine and independent
   recovery database to schema 16 separately with their administrative credentials.
   Existing 9→13→14 qualification is extended by the timezone batch’s 14→15 check;
   opaque payloads are preserved. Schema 15 fences older UTC-only coordinators.
   See [timezone scheduling](scheduling.md) for retained-rule and rollback behavior.
5. Start the new release. Readiness remains false while durable admission is draining.
   Confirm storage ownership, current recovery epoch, credentials, workflow registry
   and worker compatibility. Reopen admission with a new command and current revision.

`GET /health/live` returns 200 when the HTTP process can respond. `GET /health/ready`
returns 200 or 503 with only `{"ready": boolean}`; it checks the storage/owner,
admission state and independent recovery epoch. Both probes are unauthenticated and
return no instance configuration. Use `Loom.Client.Service.live/1` and `ready/1`.
Existing host supervision stops the listener if its database pool or instance dies.

Rollback means stopping the candidate and deploying a binary explicitly compatible
with the current schema. There is no automatic schema downgrade. Never roll back the
independent recovery authority with an engine checkpoint. Multi-owner failover,
load-balanced coordinators and mixed-version rolling upgrades remain outside this profile.

## Credential rotation

The release example accepts `LOOM_CREDENTIAL_FILE`. A trusted host can install
`Loom.Server.Credentials.resolver(file)` directly as its authentication callback.
The bounded JSON document has this shape:

```json
{
  "version": 1,
  "credentials": [{
    "token_sha256": "<64 lowercase hexadecimal characters>",
    "scope": {"application": "atomic", "tenant": "account", "resource": "runs"},
    "actor": {"id": "atomic-worker", "authority_ref": "deployment-v1"},
    "roles": ["worker"],
    "workflows": [["generate", "1"]]
  }]
}
```

Generate a high-entropy bearer secret of at least 24 bytes; store only its SHA-256
fingerprint in the file. Install the complete next file by atomic rename on the same
filesystem, with permissions limited to the service owner. Keep old and new entries
during a planned overlap, switch clients, then remove the old entry. Every request
re-reads the file; revocation takes effect on the next authentication. Invalid or
unreadable files fail closed. Maximum: 64 KiB, 64 credentials and 64 named workflow
versions per credential. A worker entry may add `"scopes"`: 1–64 further exact scope
objects it may serve ([multi-scope workers](../packages/loom_server/API.md#multi-scope-worker-credentials));
other roles may not. Worker credentials have exactly the worker role; keep
application, operator and accounting authority separate according to host policy.
Native authorization still runs for every operation. The resolver is not an identity
issuer; an external issuer or deployment system owns token distribution and rotation.
Use TLS or trusted private ingress; the release fixture binds to loopback.

## Restore an active checkpoint

Close the independent authority with `restore_begin` before restoring the engine.
Fence external product writers and stop/reconcile runtime sessions independently.
Start the restored owner with its epoch closed. Automatic execution stays disabled.
For each interrupted workflow, obtain `restore_preview` and have the trusted verifier
review its workflow digest, attempt digests, canonical calls and external receipts.
Call `restore_settle` with the workflow ID, reviewed revision, closed epoch, stable
command ID and verified receipt reference.

The verifier implements `verify_workflow_recovery(instance_id, epoch, workflow_id,
receipt_ref, options)`. It returns known usage for every attempt, exact settlements
for every canonical call, counter floor, workflow/attempt digests and affirmative
external-writer/session evidence. See the executable [restore fixture](../packages/loom_server/scripts/qualify_active_restore.exs).
Loom rejects missing/unknown outcomes, changed digests and attempts to rewrite
existing settled call evidence. At most 128 attempts and 128 calls per attempt are
accepted by this closeout protocol. An unresolved larger workflow needs a separately
designed recovery procedure; do not fabricate partial evidence.

Settlement closes the workflow as **cancelled** while retaining verified effects and
usage. It does not invoke downstream operations or automatically resume the graph.
Parents and children must each be resolved before global reconciliation can succeed.
Late worker mutations are rejected. After all interrupted work is settled, run
`restore_reconcile` using independently verified missing-interval evidence, restart
the instance to load the advanced epoch/counters, then `restore_open`. New work needs
a new business decision and submission. Uncertain external effects keep recovery closed.

Custom recovery adapters must implement `status/2`, scoped `admit/6`,
`scope_status/3`, `retire/4`, `forget/4`, `begin_recovery/4`, `reopen/4`, `verify/4`
and `verify_workflow/5`. Startup rejects older adapters instead of bypassing scope
retirement. The supplied PostgreSQL adapter implements this contract.

## Retire identities and clean archives

Finish and archive work first. `scope_retire` permanently closes the exact credential
application/tenant/resource namespace in the independent authority. This cannot be
undone by restoring the engine or deleting local rows. Reusing the namespace is not
supported; a future product incarnation needs a new namespace.

`scope_expire` removes up to eight verified pruned workflow identities per command,
children before parents. Replay the same command after an uncertain outcome, then
use a new ID for the next page. Unarchived or unresolved workflows block the page.
Archive manifests and lossless evidence remain readable with current scoped authority.
Schedule occurrences keep their deduplication identity and `expired_workflow_id`.
Attempt charges move atomically into historical accounting. Canonical provider calls
remain visible with `accounting_included: false` and `charge_call_id` pointing to the
aggregate charge owner, so money is counted once. Apply later corrections to that
owner; direct corrections to the retained canonical evidence are rejected. History
quotas still apply: increase the reviewed quota if expiry needs more retained rows.
Financial history and independent retirement tombstones are intentionally retained.

`archive_gc_preview`/`archive_gc_prune` scan pages of at most 32 files with a minimum
age of one hour. Prune requires the exact preview digest and stable command ID. The
saved plan survives partial deletion and lost replies; each retry protects current
manifest references again. GC and archive publication share the single-owner lock.
Only the built-in file adapter and an exclusively owned directory qualify. New empty
directories get an instance ownership marker; legacy unmarked or shared directories
cannot enable GC implicitly. Current limits: 1,000 retained manifests and 10,000
directory entries per GC inventory. Exceeding these bounds fails closed. This does
not qualify arbitrary object stores or filesystem power-loss durability.

## Operator dashboard and qualification

The dashboard Storage page includes service/recovery/namespace controls, worker
inventory, named pools, capacity, budget and attention. Its host resolver may return
`{:ok, client}` from `service_client(access)`; credentials remain server-side and are
resolved for every request. Supply trusted `pool_names` in resolved access to inspect
up to 16 pools. Embedded hosts use the native SDK. Confirmation re-resolves workspace
identity, authority and command revisions; unknown results preserve the exact command
for retry. Existing workflow-detail pages still require their normal host integration.

Run `python3 scripts/check_service_release.py --output /tmp/loom-s6` for disposable
PostgreSQL HTTP, active rollback and measured two-application load/soak qualification.
The [S6 record](archive/design/s6-service-release.md) defines the workload, thresholds
and evidence. Full PostgreSQL HTTP/Airlock, packaged release, native engine and SDK
checks are separate required gates. These local deterministic measurements are not
production throughput or paid-provider compatibility guarantees. External application cutovers and live provider qualification remain separate
work in their owning deployments. [Agent authoring tooling](authoring.md) is
implemented; see the [current roadmap](internal/roadmap.md) for remaining evidence gates.
