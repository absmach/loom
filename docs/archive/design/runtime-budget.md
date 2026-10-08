# Runtime instance budget administration

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D5 native/SDK/dashboard checkpoint. A persisted setting controls the cumulative instance
microunit ceiling used by [operation budget admission](operation-budgets.md).
It never resets spend, changes denomination or adjusts verified usage.

## API and authority

```elixir
{:ok, current} = Loom.budget(instance, context)
command = Loom.Budget.change(current, "budget-review-42", 2_000_000, "Reviewed allowance")
{:ok, receipt} = Loom.set_budget(instance, context, command)
{:ok, saved} = Loom.budget_result(instance, context, "budget-review-42")
```

Native facades are `loom_query:budget/3`, `loom_control:set_budget/3` and
`loom_query:budget_result/3`. Queries require only `schema_version: 1`; receipt
queries additionally require `command_id`. A strict change command contains
`schema_version`, `command_id`, `expected_revision`, `budget_microunits` and a
nonblank UTF-8 `reason` of at most 4096 bytes. Amounts are integers from 0 through
9,007,199,254,740,991. Native `null` (SDK builder `nil`) explicitly disables new
budget admission checks, including the workflow ceiling. It is not an unlimited
accounting mode: operations admitted while disabled receive no budget reservation.

Separate instance administration permission `manage_budget` receives
`#{instance_id, command}`. Workflow, worker/admission administration and usage
settlement/correction permissions do not grant it. The change affects every scope
sharing the instance. `observe_budget`, with `#{instance_id}`, permits current
setting and creating-actor/scoped receipt reads. Read/list/observe_capacity do not
grant budget observation. Hosts must explicitly map these capabilities to current
trusted authority. The demo operator is an instance administrator.

The current snapshot contains only `schema_version`, `instance_id`, `revision`,
`budget_microunits` and `enabled`. Disabled is `null`/`false`; zero is `0`/`true`.
There are no other tenants' charges, counts, identifiers or inferred headroom.
Receipts contain command/instance/scope/actor IDs, previous/new amounts, expected/new
revisions, reason and acceptance time. They retain no authority reference.

## Ordering, receipts and accounting

The existing capacity owner serializes administration. It checks current authority
when processing each command, locks the persisted budget setting inside the store
transaction, then rechecks authority before committing. Policies must be quick,
retry-safe and non-reentrant; they must not dispatch work. Admission reads this same
setting inside the transaction that creates its attempt, including when disabled.
A committed setting therefore reaches coordinators created before the command.

A new command at the exact revision atomically saves the setting and immutable
receipt and increments the revision, even for a same-value change. Stale commands
produce no receipt. Exact creator/scope replay returns its original receipt after
current authorization; it never restores an older limit. Reusing an ID with changed
content conflicts. Other actors cannot replay a receipt; cross-actor/scope receipt
reads return not_found. Worker, outstanding-operation and budget controls have
independent revisions and command namespaces. A lost caller can read its receipt
or explicitly retry the identical command; no observer automatically submits one.

Admission still compares verified effective usage plus unresolved reservations plus
the proposed reservation with both instance and workflow ceilings. Corrections and
overruns keep their existing accounting rules. Lowering below accumulated usage
or held reservations preserves everything and refuses new admissions until the
inequality is satisfied. Raising the ceiling does not retry failed work, resume
suspended workflows or increase a workflow's own limit.

Zero is not an unconditional stop switch. If existing charges and reservations are
zero, an explicit zero reservation can still be admitted. Use outstanding-operation
limit zero when all new operation admissions must stop. Worker slots, outstanding
reservations, operation allowances, deadlines and workflow limits are separate.

Disabling does not erase accounting or release old reservations. Original budgeted
attempts still settle against their pinned envelope with separate `settle_usage`
authority, including late inspections. Re-enabling counts all retained charges and
reservations. Unaccounted dispatched work from a disabled interval or older history
causes `budget_history_unknown`; it is never inferred as free. There is no backfill,
accounting reset, refund, periodic replenishment or legacy invoice import in this API.
Missing reserve configuration continues to fail closed. Submission remains accepted;
denial happens when an operation becomes ready, without invoking its adapter.

The workflow continuation contract pins whether budgeting was enabled. Numeric
ceiling changes retain compatibility; changing enabled/disabled mode makes explicit
continuation incompatible until the pinned mode matches again. Restoring that mode
never automatically resumes work and cannot repair unknown accounting history.
Existing operation envelopes and historical admission limits remain unchanged.

## Startup, upgrade and restore

The first owner initialization seeds revision 0 from `budget_microunits`; omission
seeds disabled. Afterwards the persisted setting wins over startup defaults,
including omission or a newly supplied value. On upgrade from a pre-budget-control
namespace, carry forward its intended startup budget: older schemas did not persist
this setting. Never change the meaning or denomination of existing microunits.

Version-1 settings use `operation_budget` in the private `capacity_controls`
namespace; receipts use `{budget_command, scope, command_id}`. They live in the
existing scoped store table with synchronous Mnesia transaction/log acknowledgement.
No receipt expiration, deletion or catalog is implemented. Missing/unsupported
settings during admission fail closed, never falling back to a startup allowance.

Store schema **9** fences older writers that would ignore budget changes or recurring schedules.
Quiesce the namespace for upgrade. Opening nonempty schema-4/5/6/7/8 data retains a
`loom-before-schema-9-*.backup` before advancing the marker. Existing settings,
receipts, attempts, corrections and index readiness versions 2/3/4 survive. Earlier
supported schemas follow their migration chain. Import accepts schema-9 targets
with existing empty-target/identity/readiness checks; this adds no accounting import.

Capacity-owner restart retains the setting and receipts. Full ETS instance loss is
ephemeral. The supported profile remains one active local owner per instance.
Full backup/restore includes settings, receipts, charges and reservations together;
it returns to the backup's recovery point and cannot retain newer acknowledgements.
The [restore preconditions](backup-restore.md) still apply.

## Dashboard contract

The Runs page offers a separate **Instance operation budget** panel only after host
`budget_actions(access)` returns `[:set_budget]`. Bulk, worker and outstanding
admission capabilities do not enable it. Confirmations require current
`authorize_action(:set_budget, access, command)` returning `:ok`, plus native
`observe_budget` and `manage_budget`. These are instance administrator capabilities;
changing the budget affects every scope sharing that instance. Legacy hosts do not
poll budget queries without opt-in or a receipt bookmark.

**Change budget** freezes the server-observed instance and revision. **Finite budget**
requires an integer amount in microunits within the native bounds. **Disabled** is
explicit, hides the numeric field and label, and preserves its draft value for a
switch back to finite. A blank finite amount never means disabled. Fields survive
live refresh and filters. Required reasons and immutable previews precede dispatch;
browser-supplied command IDs, instances, scopes and revisions cannot replace the
server command. Zero explains its free-operation semantics; disabled explains both
ceilings, absence of new reservations and preservation of older accounting. Mode
changes warn about pinned continuation compatibility and unknown accounting history.

The asynchronous worker resolves fresh host access, checks unchanged instance and
context binding, and reauthorizes the exact command before calling the SDK. Native
authority is checked by the owner as usual. Stale revisions reject without silently
retargeting the preview. Workspace/access changes, leaving Runs or remounting clear
unconfirmed commands. A pending caller is cancelled on navigation; late results
cannot repopulate another workspace. Cancellation of a caller does not undo a
command already accepted by the engine.

The `budget` URL parameter passively reads the creator's scoped receipt. Current
settings and historical receipts remain distinct; reload and reconnect never apply
changes. Unknown bookmarks cannot reconstruct commands. An uncertain response permits
explicit identical retry only while that command remains in the local session.
Receipt reads recheck current observation authority. Closing removes the local
request, not its durable receipt or setting. Worker, admission and budget drafts,
revisions and URL parameters remain independent through filters and request closure.

## Qualification and remaining scope

Native ETS/Mnesia tests cover strict bounds, scoped immutable receipts, independent
controls, concurrent revisions and last-budget races, admission/change ordering in
both enabled and disabled modes, zero-cost work, workflow limits, unknown history,
corrections/overruns, current authority after owner/store waits, caller loss, child
restart and unsupported settings. Three separate VMs verify abrupt changes, changed
startup defaults, retained charges/reservations and full restore. Store tests retain
schema-6 settings/receipts and accounting through migration and pre-migration restore.

SDK tests exercise real queued and running workflows, late settlement while disabled,
retained spend after re-enabling and continuation compatibility. The existing D3
compatibility fixture now verifies that changed boot defaults cannot override the
persisted disabled mode. Combined checks are recorded in [validation](../validation.md).
All fixtures are deterministic; no paid provider is invoked.

Dashboard tests cover independent opt-in, strict amounts, frozen identity/revisions,
current authority, cross-scope settings, isolated instances, interrupted callers,
passive historical receipts and real budget-denied workflow admission. Chromium
checks finite/zero/disabled choices, hidden disabled amounts, retained drafts,
keyboard confirmation, mobile layouts and passive reload/reconnect. Existing usage
projections continue to report effective per-attempt accounting and cohort totals;
those totals are not instance headroom. No new telemetry series are added. Admission
still scans instance attempts; this checkpoint does not qualify fleet-scale throughput.
[Recurring schedules](recurring-schedules.md) are implemented and included in
[D5 qualification](../d5-qualification.md). Broader archival/legacy accounting
remains separate work.

Current store schema 9 additionally fences older readers/writers that ignore
[host attempt-report revisions](attempt-reports.md). Existing logical records and
index versions are preserved; stop older writers before upgrading.
