# Runtime outstanding-operation capacity

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D5 adds native/SDK administration of the durable operation admission ceiling.
This is separate from [local worker slots](runtime-capacity.md): queued, running
and unresolved remote operations retain reservations under the
[existing outstanding-operation rules](operation-capacity.md).

## Commands and observations

```elixir
{:ok, current} = Loom.outstanding_capacity(instance, context)
close = Loom.Capacity.outstanding_change(current, "close-42", 0, "Drain outstanding work")
{:ok, receipt} = Loom.set_outstanding_capacity(instance, context, close)
{:ok, saved} = Loom.outstanding_capacity_result(instance, context, "close-42")

{:ok, closed} = Loom.outstanding_capacity(instance, context)
# Use an explicit finite limit, or nil to remove the ceiling.
reopen = Loom.Capacity.outstanding_change(closed, "reopen-43", 20, "Maintenance completed")
{:ok, _} = Loom.set_outstanding_capacity(instance, context, reopen)
```

Native facades are `loom_query:outstanding_capacity/3`,
`loom_control:set_outstanding_capacity/3` and
`loom_query:outstanding_capacity_result/3`. The current query takes only
`schema_version: 1`; a receipt query adds `command_id`. Commands require an exact
`expected_revision`, `command_id`, `max_outstanding` and a nonblank UTF-8 `reason`
(up to 4096 bytes). The limit is an integer 0..1,000,000 or native `null` for
unlimited. The SDK builder translates `nil` to `:null`; SDK observations expose
`:null`, consistent with other public projections. Extra fields, client identities,
filters, worker limits and budget changes are rejected.

A snapshot contains `schema_version`, `instance_id`, `revision`,
`max_outstanding` and `admission_closed`. It exposes no hidden counts, workflow IDs,
queue contents or free-capacity estimate. A receipt records command/instance/scope/
actor identity, expected/new revision, previous/new limit, reason and acceptance
time. Authority references are not persisted. Local worker and outstanding controls
have independent revisions and command namespaces; their command IDs may coincide.

The setting and receipt commit atomically before success. Reusing an ID with the
same actor and payload returns its original receipt without restoring its old
limit. Changing a bound payload conflicts; a fresh stale revision rejects without
creating a receipt. Same-value new commands still advance the revision. Lost
callers and timeouts may have committed: read the receipt or explicitly replay the
identical command. Reads never change admission. Receipts have no expiry, deletion
or listing API, and total receipt count is not bounded.

## Authority and admission ordering

`manage_outstanding_capacity` is a separate instance administration permission.
Its resource is `%{instance_id: id, command: exact_command}`. Workflow permissions
and `manage_capacity` do not grant it: the change affects every scope sharing the
instance. `observe_capacity`, with `%{instance_id: id}`, permits current-setting
reads and the creating actor's receipts in the current scope. Other actors/scopes
see missing receipts. Missing policy, callback failures and non-allow values deny.

The capacity owner rechecks current management permission when processing a
command and again after acquiring the persisted setting lock, including replay.
The latter covers waiting behind an admission transaction. Policy callbacks must
be prompt and repeatable, must tolerate transaction retries, and must not call back
into the capacity owner. They must not dispatch external work.

Every embedded scheduler reads the current setting **inside the same transaction
that checks held reservations and inserts the new attempt**. Existing coordinators
therefore see runtime changes. Commands and admissions serialize on this setting:
an admission committed before a close remains valid; an admission ordered after it
is denied. Mnesia and ETS use their existing transaction contracts. Missing or
unsupported settings fail closed at admission rather than falling back to a larger
startup limit. Internal standalone paths retain their existing configuration rules.

Zero closes new operation admissions; workflow submission itself remains allowed.
A newly ready operation fails with `operation_capacity_denied` under the existing
rules, without invoking its adapter or waiting automatically. Lowering a positive
ceiling below held usage preserves all reservations and refuses new admissions
until usage falls below the ceiling. Legacy unresolved records still count.

Already admitted queued work can still start, and active/remote work continues.
Use the separate worker pause if local starts must also stop. Reopening admission
does not retry previously denied work, resume suspended workflows, release uncertain
reservations, alter deadlines or change budgets. Historical `limit_at_admission`
values are immutable evidence, independent of the new current setting.

## Persistence, upgrades and observations

On first capacity-owner initialization, `capacity.max_outstanding` seeds the
persisted setting (default unlimited) at revision zero. When upgrading a legacy
namespace, carry forward the intended startup `max_outstanding`: schemas through 5
did not persist that ceiling. Subsequent startup changes do not overwrite it. Store settings and receipts use the existing scoped
`capacity_controls` namespace. Owner restart retains them; a full ETS instance
shutdown remains ephemeral. The supported profile is one active local owner per
instance, not distributed ownership or active-active scheduling.

Mnesia schema **9** fences older writers: schema-5 binaries ignore this setting,
and schema-6 binaries ignore persisted budget administration; schema-7 binaries do not recover recurring schedules. Quiesce writers for upgrade.
Opening a nonempty schema-4/5/6/7/8 namespace retains a `loom-before-schema-9-*.backup`
before advancing its marker. Existing workflows, worker settings/receipts and
index readiness versions 2/3/4 are preserved. Older backups follow the existing
migration chain. Unknown schemas/setting versions fail closed. Offline import
accepts schema-9 targets and retains empty-target, identity and readiness checks.

A full backup contains settings, receipts and outstanding attempts together.
Restore reinstates that recovery point, not later acknowledged changes; the
[restore preconditions](backup-restore.md) still apply. Abrupt restart with different
boot defaults cannot reopen admission or discard unresolved reservations.

The dashboard's existing **Durable operation reservations** panel and SDK
execution projections read the persisted ceiling with the reservation snapshot.
They preserve finite/zero/unlimited/hidden distinctions and historical per-attempt
limits. An independently opted-in dashboard editor also changes this ceiling.
[Budget administration](runtime-budget.md) now has independent native/SDK commands;
its dashboard editor and recurring scheduling remain separate work. Existing 18 telemetry
series are unchanged. Admissions still scan instance executions; these checks do
not establish fleet-scale throughput or administration latency.

## Dashboard contract

Hosts opt in with `outstanding_capacity_actions(access) -> [:set_outstanding_capacity]`
and `authorize_action(:set_outstanding_capacity, access, command) -> :ok`. This is
independent of local worker and bulk controls. The host checks instance administration;
native `manage_outstanding_capacity` and `observe_capacity` remain required. Hosts
without the new callback gain no admission editor or current-setting polling.
An authorized bookmarked receipt remains readable without management opt-in.

On Runs, **Outstanding operation capacity → Change admission limit** freezes the
instance and revision. Choose **Finite limit** (0..1,000,000) or explicitly choose
**Unlimited**, supply a reason and review the exact old/new ceiling before confirming.
A blank finite number is invalid. The zero preview explains that newly ready operations
fail admission, workflow submission stays open and already admitted queued work can
continue. Reopening does not retry denials or resume suspended workflows.

The LiveView retains mode, number and reason across refresh/filter changes. Confirmation
runs asynchronously with a fresh host binding and permission, then native authority.
Stale revisions reject without replacing the preview. Workspace/session/instance
changes, leaving Runs and remounts clear unconfirmed drafts. Worker and admission
controls retain separate drafts, revisions and receipt parameters.

The `outstanding` bookmark only reads the creating actor's scoped receipt. Historical
receipts appear separately from the current ceiling; reload and reconnect never submit
a command. An interrupted local request can be explicitly retried only while the exact
command remains in that session. Missing receipts do not reconstruct commands.
Observation revocation clears drafts and receipts. Closing a request removes its UI
state without deleting the saved receipt or undoing the accepted setting.

## Qualification

Native ETS/Mnesia fixtures cover strict bounds, immutable receipts, scope/actor
isolation, independent worker controls, concurrent edits, admission/change ordering,
last-slot races, existing/legacy reservations, revoked permission after owner/store
waits, lost callers, owner restart and unsupported settings. Three separate VMs
qualify abrupt closure, changed startup defaults, retained reservations and full
backup restore without replaying an older limit. Schema-4/5 migrations preserve
workflows and worker receipts; import retains readiness and empty-target checks.

The SDK fixture closes admission while a workflow is running and another operation
is queued. The queued reservation still executes; the already-running workflow's
next operation is refused. Reopening does not retry it. Shared-scope observations
and the host dashboard verify the effective ceiling separately from local workers.
Combined qualification is recorded in [validation history](../validation.md).
All fixtures are local and deterministic; no paid providers are called.

Dashboard package and host tests cover separate opt-in, finite/zero/unlimited input,
frozen identities, stale revisions, host/native/observation revocation, shared versus
isolated instances, concurrent worker drafts, passive receipts, single-flight dispatch,
interrupted callers and real workflow denial without automatic retry. Chromium covers
keyboard confirmation, refresh-preserved fields, desktop/mobile layout and historical
receipt reload/reconnect after reopening admission.

Current store schema 9 additionally fences older readers/writers that ignore
[host attempt-report revisions](attempt-reports.md). Existing logical records and
index versions are preserved; stop older writers before upgrading.
