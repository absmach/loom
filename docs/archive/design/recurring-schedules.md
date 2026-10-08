# Recurring workflow schedules

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Historical D5 record:** current cron/timezone behavior, PostgreSQL schema 15 and
upgrade instructions are in [Timezone scheduling](../../scheduling.md). The original
UTC-only and Mnesia descriptions below document the earlier checkpoint.

D5 native/SDK/dashboard contract. A scoped schedule owns an immutable workflow definition
and input, a fixed UTC interval, a durable next-due cursor and occurrence history.
Creation, pause/resume and manual triggers are explicit commands with required
reasons and durable creator/scoped receipts. Opt-in dashboard controls provide
approved-template creation, exact confirmations, passive receipts and occurrence
history. See [D5 qualification](../d5-qualification.md) for the closed scope.

## Supported time and ownership policy

This profile accepts `timezone: "UTC"` and fixed intervals from 1,000 through
31,536,000,000 milliseconds. The start is an absolute positive Unix millisecond
value. UTC intervals have no local calendar, daylight-saving or cron interpretation;
other timezones are rejected. The definition, input, interval, start, timezone and
misfire policy cannot be edited. Pause the old schedule and create a new ID to change
them. IDs cannot be reused or deleted in this checkpoint.

The existing local instance recovery owner serializes schedule administration,
manual triggers and automatic discovery after workflow recovery finishes. One timer
checks persisted schedules approximately once per second; at most 16 schedules are
processed per pass. Round-robin discovery prevents a repeatedly unavailable submission
from starving other schedules. A maximum of 128 retained schedules per instance
bounds catalog scans across scopes. This is a single active local owner profile,
not a distributed lease or fleet throughput qualification. ETS owner-child restart
retains records, but complete ETS instance loss remains ephemeral.

Each automatic due pass considers all slots from the persisted cursor through the
current UTC time, then advances to the slot after the latest due time:

- `coalesce` submits only the latest due slot and records the count of older missed
  slots. An extended outage never creates one workflow for every missed interval.
- `skip` submits that latest slot only when its lateness is at most
  `misfire_grace_ms`; otherwise it records a skipped occurrence covering the whole
  window. Grace must be nonnegative and strictly smaller than the interval.
- `missed_count` includes every slot discarded by that decision. One history entry
  records the first and latest due times for the window. It is not one row per miss.

The cursor is fixed to the original cadence and never moves backward. A backward
clock adjustment does not repeat consumed slots; forward jumps use the same misfire
policy. At the maximum representable due timestamp, advancing past the limit disables
automatic scheduling and exposes a null next due time. Timer latency and clock
correctness remain host responsibilities; subsecond or exact-time delivery is not
promised. Automatic runs default to allowing overlap; S4 adds immutable `overlap: forbid`
with durable prior-run checks and recorded skipped occurrences. Normal worker, admission, workflow and budget
limits apply independently to every new workflow.

Pause stops new automatic claims. It neither cancels an already claimed occurrence
nor changes a workflow. Resume retains the cursor, so the selected misfire policy
also covers time spent paused. Manual triggering is allowed while paused, has its
own permission, does not move the automatic cursor, and does not change enabled
state. Schedule revision changes only with administration; occurrence sequence is
separate, so regular firing does not invalidate a pause preview.

## API and authorization

Native controls are `loom_control:create_schedule/3`, `set_schedule/3` and
`trigger_schedule/3`. Queries are `loom_query:schedule/3`, `schedules/3`,
`schedule_history/3` and `schedule_result/3`. The SDK has matching `Loom` methods;
`Loom.Schedule.create/5`, `change/4` and `trigger/3` build exact commands. The create
builder defaults to paused and requires explicit timing, misfire policy, grace and
reason. All commands require a nonblank UTF-8 reason of at most 4096 bytes.

Every identity includes the exact trusted context scope and instance. Automatic
occurrences retain the creating actor's context; the host must resolve its authority
reference against current grants every time. It is not a durable permission grant.
Changing enabled state does not transfer execution identity to another administrator.
Manual occurrences use the triggering actor's context.

| Capability | Resource and behavior |
| --- | --- |
| `manage_schedules` | Instance, exact scope/schedule ID, action and full create/set command; checked by the owner after taking the schedule lock, including receipt replay |
| `trigger_schedule` | Instance, scope/schedule ID, action and exact manual command; checked at admission/replay and again before a new workflow submission |
| `run_schedule` | Instance, scope/schedule ID and exact generated submission; checked afresh for every automatic submission |
| `submit` | The normal workflow submission authority, required in addition to trigger/run permission |
| `list_schedules` | Instance and exact scope; each returned row also needs `read_schedule` |
| `read_schedule` | Instance, scope and schedule ID; permits current state, history and the creating actor's administration receipts |
| `read` | Normal workflow permission, additionally required before exposing a workflow link in occurrence history |

Schedule permissions do not grant workflow dispatch, settlement, worker or budget
administration. Host policy remains prompt, retry-safe and non-reentrant; it must not
call the recovery owner while authorizing its command. Normal operation registry,
definition validation, execution authority and resource admission still apply.
A blocked occurrence stores its reason without submitting a workflow. Restoring a
grant does not retry that occurrence; later due slots or a new explicit manual
command are separate requests. A temporarily unavailable submission retains its
pending identity for another discovery pass.

Queries are passive. Current projections omit definition/input and authority
references; history omits stored contexts and submissions. Unauthorized workflow
links are null and marked withheld. Lists are sorted by schedule ID with `after_id`;
history is ordered by occurrence sequence with `after_sequence`. Both page at most
100 entries; history fetches exact sequence keys instead of scanning all occurrences.

## Durable delivery and receipts

A transaction advances the due cursor and records a pending occurrence before
submission. Manual admission atomically records its occurrence and immutable command
receipt. Occurrence identity hashes the instance, scope, schedule ID and either its
scheduled UTC slot or manual command ID. The workflow submission uses that identity
as its command ID and host run ID. It always retains the exact original template.

If the owner dies before submission, discovery submits the saved intent after fresh
authority checks. If workflow creation committed before occurrence acknowledgement,
recovery finds that workflow by its deterministic ID and verifies its submission
digest. It records acceptance without submitting or restarting the workflow. Existing
workflows keep normal conservative recovery: interrupted work may suspend and needs
explicit continuation. Schedule recovery never creates a replacement workflow or
replays an operation merely because its occurrence acknowledgement was missing.

This guarantees at most one workflow identity per occurrence within the intact local
store. It does not promise exactly-once external effects, successful execution or
preservation of acknowledgements newer than a restored backup. An accepted trigger
receipt means the occurrence request is durable; consult occurrence history for
submission outcome and the workflow for execution outcome.

Command IDs share one schedule-administration namespace within the scope. Exact
creator replay returns the original receipt without changing state or submitting
again. Changed content conflicts; another actor cannot replay or read that receipt.
New set/trigger commands must match the current revision; stale commands save no
receipt. Trigger replay does not depend on the current revision. Unknown receipt
links never reconstruct commands. Receipts and occurrence history have no expiry or
delete API; workflow event retention does not prune them. Payload/template archival,
schedule deletion, calendar/cron scheduling and a wider scaling profile are separate.

## Store and recovery qualification

Logical namespaces `workflow_schedules`, `schedule_commands` and
`schedule_occurrences` use the existing instance-scoped physical Mnesia records and
sync-log acknowledgements. Schema **8** prevents older binaries from reopening a
store while ignoring its schedules. Nonempty schema-4/5/6/7/8 namespaces retain a
`loom-before-schema-9-*.backup` before advancing the marker; settings, receipts,
accounting and index readiness versions 2/3/4 remain unchanged. Import accepts
schema-9 targets under existing identity, empty-target and readiness constraints.
Unsupported schedule record versions fail startup rather than silently resetting.

Full backup includes schedule templates, cursors, pending intents, occurrences,
receipts, workflow records and counters together. Restore returns to that recovery
point and discards newer acknowledgements. Follow the existing
[quiescent restore preconditions](backup-restore.md), including coordination with
host-owned external effects. There is no partial schedule restore.

Native tests cover time boundaries, strict schemas, scopes/permissions, exact
receipts, independent submit authority, competing revisions, pause, coalescing,
skipping and both owner-loss windows on ETS/Mnesia. SDK tests execute actual local
workflows and verify pagination, passive receipts and automatic firing. The four-VM
qualification abruptly stops before submission and while acknowledgement is blocked
after workflow creation, then verifies revoked-authority recovery and full restore.

From the repository root, run:

```sh
python3 scripts/check_host_recurring_schedule.py
```

It owns temporary stores, prints a PASS message for each boundary and ends with a
JSON `"result": "passed"`. It does not contact provider accounts or live previews.
The combined release qualifier includes it alongside the existing dashboard checks.

## Dashboard management

The host opt-in `/schedules` page creates paused schedules from a bounded approved
catalog; it offers no arbitrary workflow/input editor. Catalog identity and contents,
instance/context binding, read permissions and write hints are rechecked before
confirmation and in the asynchronous worker. Server-generated command identities and
native revision checks bind reviewed changes. A changed template requires another
review. Saved receipts and polling are passive; a lost caller can explicitly retry
only its retained identical command. Reconnect never recovers a mutation from URL
parameters. Read revocation clears private state; changing workspace cancels the
caller and discards old drafts/results. Already accepted native work is not undone.

Current state, historical receipt and occurrence outcomes occupy separate cards.
Automatic creator authority and manual actor authority remain distinct. History links
require normal workflow read permission. Creation defaults to paused, skip grace is
hidden when irrelevant, and all timing labels use UTC. Catalog/history pagination is
bounded to 20 rows, with latest history following until the user selects an older
page. These UI additions do not expand the native delivery or lifecycle guarantees.

Current store schema 9 additionally fences older readers/writers that ignore
[host attempt-report revisions](attempt-reports.md). Existing logical records and
index versions are preserved; stop older writers before upgrading.
