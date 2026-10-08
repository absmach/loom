# Runtime local worker capacity

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D5 adds authorized native/SDK commands and an opt-in dashboard editor for the
shared local worker ceiling. [Outstanding-operation limits](runtime-outstanding-capacity.md)
have separate native/SDK/dashboard controls, as do [budgets](runtime-budget.md)
and [recurring schedules](recurring-schedules.md). Remote executor resizing remains
separate work. See [D5 qualification](../d5-qualification.md).

## Public contract

```elixir
{:ok, current} = Loom.capacity(instance, context)
command = Loom.Capacity.change(current, "pause-42", 0, "Drain local workers for maintenance")
{:ok, receipt} = Loom.set_capacity(instance, context, command)
{:ok, saved} = Loom.capacity_result(instance, context, "pause-42")

# Fetch a new revision before restoring a reviewed positive limit.
{:ok, paused} = Loom.capacity(instance, context)
resume = Loom.Capacity.change(paused, "resume-43", 4, "Maintenance completed")
{:ok, _} = Loom.set_capacity(instance, context, resume)
```

Native methods are `loom_query:capacity/3`, `loom_control:set_capacity/3` and
`loom_query:capacity_result/3`. The current-state query accepts only
`#{schema_version => 1}`; the receipt query adds `command_id`. The command requires
`schema_version: 1`, `command_id`, `expected_revision`, `max_workers` (integer
0..1024) and a nonblank reason of at most 4096 UTF-8 bytes. Extra fields, filters,
client identity, outstanding limits and replacement budgets are rejected.

The current snapshot contains `schema_version`, `instance_id`, `revision`,
`max_workers` and `paused`. It exposes no other tenants' workflow counts, queues,
lease references, process IDs or costs. The accepted receipt contains the instance,
creator actor ID, exact scope, command ID, expected/new revisions, previous/new
limits, original reason and acceptance timestamp. Authority references are not
persisted in these records. Reading a receipt never changes the effective limit.

## Authority and identity

`manage_capacity` receives `%{instance_id: id, command: exact_command}` and must
require instance administration authority. The limit affects **every scope in
that instance**; a tenant's ordinary workflow permissions are insufficient.
`observe_capacity`, with `%{instance_id: id}`, permits current limit/revision reads
and receipt reads for the current creator actor in the current scope. Other actors
or scopes see a missing receipt. Only the full explicit permission grants access;
missing policy, callback exceptions and other return values deny.

The capacity owner validates and authorizes each command when processing it,
including replay. A command queued while the owner is busy cannot rely on earlier
permission. Policy callbacks must return promptly and must not synchronously call
back into that capacity owner. Context and instance selection remain host-owned.

Command IDs bind payload and creator within the instance/scope namespace. Changing
the reason, revision or limit conflicts. A different actor cannot reuse the same
scoped command ID. A fresh stale revision is rejected without a receipt; concurrent
commands for the same revision admit at most one change. Every accepted new command
increments the revision, including a same-value change. Replaying an accepted
command returns its original receipt and **does not restore its old limit**.
Read-only result queries require observation permission rather than change authority.

## Pause, drain and resume

Zero pauses new local worker starts. Existing active leases continue; no work is
cancelled, no external effect is declared stopped and no usage is erased. New work
can still be admitted and queued under existing workflow, outstanding-reservation,
budget and deadline rules. This is not a submission freeze or a queue-size limit.
Already submitted remote work continues independently of local slots.

Lowering a positive limit below active usage drains naturally. Explicit release
and owner death cannot grant another queued lease while active usage remains at
or above the new ceiling. Raising the limit dispatches eligible queued work using
the existing priority/round-robin behavior, with existing budget checks. Normal
workflow checks still govern dispatch. Receipt acceptance confirms the capacity
change, not completion of queued work or successful external execution.

One capacity owner serializes local changes with requests/releases. Settings and
receipt commit atomically before the in-memory limit changes or queue dispatch.
If the caller disappears, the owner may still commit: recover the receipt or replay
the identical command. A timeout is not proof of rejection. Queue processing and
store latency can exceed the caller's timeout; replay never reapplies an old limit.

## Persistence, upgrades and restore

On first initialization, the embedded capacity owner persists the boot
`capacity.max_workers` value (default 4, startup range 1..1024) as revision zero.
Afterwards the stored value is authoritative: changing boot configuration does not
overwrite it. Use an authorized command to change it. Other boot capacity options
retain their existing semantics. The private legacy `set_limit` helper rejects
changes to managed embedded instances so it cannot bypass durable controls.

The `capacity_controls` logical namespace stores a version-1 setting plus immutable
command receipts. Mnesia uses its existing scoped-record table and synchronous
transaction/log acknowledgement. Worker controls introduced schema 5; current
schema **9** also fences older outstanding-admission, budget and recurring-schedule behavior. Index readiness
versions remain 2/3/4. Upgrade requires quiescent writers and retains
`loom-before-schema-9-*.backup` for a nonempty schema-4/5/6/7/8 namespace before changing
its marker. Workflows, worker settings and command receipts remain intact. Restored older supported schemas follow the same migration;
unknown schemas and unsupported setting versions fail closed. Offline import
recognizes schema-9 targets while retaining all index/empty-target requirements.

The supported profile remains one active local owner per instance. Capacity-owner
failure restarts dependent services under the existing conservative workflow
recovery policy. The ceiling and receipts survive; queued leases themselves are
not durable. Increasing the ceiling does not resume suspended workflows or replay
accepted operations. ETS retains settings across a child restart while its store
owner survives, but full instance loss is ephemeral.

Full-node backups include settings and receipts in the same scoped table. Restore
reinstates the capacity at that backup's recovery point; it cannot preserve changes
newer than the backup. The [full restore preconditions](backup-restore.md) still
apply. Receipts have no expiry, deletion or listing API and total receipt count is
not bounded. Legacy standalone capacity/accounting import is not added. The
existing 18 API telemetry series are unchanged; these administrative APIs add no
new metrics or tracing spans. Earlier D4 load measurements do not qualify capacity
change latency or queue-drain throughput.

## Dashboard contract

Hosts explicitly return `[:set_capacity]` from `capacity_actions/1` and implement
`authorize_action(:set_capacity, access, command)` returning `:ok`. Existing action
and bulk callbacks do not enable these controls. Require instance administration,
not tenant workflow rights. Native observation and management policies still apply.
The demo operator opts in; production hosts must supply their own administrator policy.

The Runs page displays current instance identity, revision and worker limit in a
separate **Local worker capacity** card. **Change limit** freezes the displayed
revision. The editor requires an integer 0..1024 and a nonblank reason (up to 4096
UTF-8 bytes). **Review change** previews the exact instance, revision, previous/new
limits and reason. Only **Confirm capacity change** submits. Filters and ordinary
refreshes preserve the preview; a concurrent change causes native stale-revision
rejection, never automatic retargeting. Workspace/session/instance changes, leaving
the Runs page and remounts discard unconfirmed state.

Dispatch is asynchronous and single-flight. The LiveView and its worker each
resolve current host access, check the complete instance/context binding, require
capacity opt-in, observe the expected instance and authorize the frozen command.
The native capacity owner checks current management authority at commit/replay.
Revoked observation clears current evidence and drafts. Host opt-out clears
unconfirmed changes; previously accepted receipts remain readable with native
observation authority.

Confirmation places only the command ID in the `capacity` URL parameter. Saved
receipts are creator/scope-bound and recovered through the public SDK; bookmarked
or unknown IDs never submit. Historical receipts and the current limit are labeled
separately. An interrupted local caller may explicitly **Retry this request** with
the identical command if its command remains in the current session. Reconnect or
remount has only the receipt ID and cannot reconstruct/resubmit a missing command.
If a caller is lost after commit, reading its receipt recovers acceptance. Closing
a request only clears the UI, not the durable receipt or capacity setting.

## Qualification

Native fixtures cover strict fields/bounds, immutable receipts, stale revisions,
actor/scope isolation, concurrent edits, revoked permission on queued commands and
replay, caller loss, pause/resume, draining through release and owner death, owner
restart, and unsupported settings. A three-VM Mnesia fixture abruptly exits after
an accepted pause, reopens with a different boot default, and restores a later
quiescent backup; old receipt replay never changes the newer limit. Schema-4 backup
migration preserves workflows/bulk receipts, and import retains readiness checks.

The SDK fixture pauses a real deterministic workflow, resumes it once, and verifies
that receipt replay cannot change the newer ceiling. Combined release evidence is
recorded in [validation history](../validation.md). No paid providers are used.

Current store schema 9 additionally fences older readers/writers that ignore
[host attempt-report revisions](attempt-reports.md). Existing logical records and
index versions are preserved; stop older writers before upgrading.
