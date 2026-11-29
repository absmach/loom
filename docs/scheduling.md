# Timezone scheduling

To start one run later, submit it with `start_at_unix_ms` or `delay_ms` instead
([delayed start](../packages/loom_server/API.md#delayed-start)); schedules are for
recurring and calendar-based runs.

Create recurring workflows with fixed UTC intervals or numeric five-field cron
expressions evaluated in an IANA timezone, or a one-off run at an absolute UTC
instant (`once: true`, `Loom.Schedule.once/6`). All use the existing schedule
commands, permissions, durable occurrence identities and overlap policy. New
schedules default to paused. A one-off schedule disables itself after its single
occurrence; a late claim follows the same `coalesce`/`skip` misfire policy.

```elixir
Loom.Schedule.cron(definition, "paris-daily", "create-paris-daily", %{}, "30 2 * * *",
  timezone: "Europe/Paris",
  start_at_unix_ms: DateTime.to_unix(~U[2026-10-24 00:00:00Z], :millisecond),
  misfire: :coalesce,
  misfire_grace_ms: 0,
  overlap: :forbid,
  reason: "Run the reviewed daily workflow at 02:30 Paris time"
)
```

From the Python, JavaScript and Go clients:

```python
loom.create_schedule("paris-daily", "report", "1", "create-paris-daily", {"region": "fr"},
                     cron="30 2 * * *", timezone="Europe/Paris", overlap="forbid")
loom.set_schedule("paris-daily", True, "reviewed", "enable-paris-daily")   # new schedules start paused
loom.trigger_schedule("paris-daily", "run once now", "paris-daily-now")
```

`createSchedule`, `setSchedule`, `triggerSchedule`, `backfillSchedule`,
`scheduleHistory`, `scheduleResult` and `scheduledRuns` in JavaScript, and
`CreateSchedule`, `SetSchedule`, `TriggerSchedule`, `BackfillSchedule`,
`ScheduleHistory` in Go, do the same. Commands that name a revision (set, trigger,
backfill) read the schedule's current one when none is given, and read it again if
another command moved it meanwhile. Event triggers work the same way:
`create_event_trigger(trigger_id, event_type, workflow, version, command_id, input,
match=[...], batch=...)`, `event_triggers`, `event_trigger` and `set_event_trigger`
(`createEventTrigger` ..., `CreateEventTrigger` ...); see [event
triggers](../packages/loom_elixir/README.md#event-triggers) for filters and batching.

Use `Loom.Schedule.next_cron(expression, instant_ms, timezone)` to preview an
occurrence, and `Loom.Schedule.timezones()` for the bundled names. HTTP, independent
client, CLI and MCP schedule creation accept the same `timezone` string; the
[OpenAPI catalogue](../packages/loom_server/priv/openapi.json) defines the request.
The dashboard's cron form includes a timezone field. Start, next-due and history
instants are always UTC, and the cadence is labelled with its timezone.

## Daylight-saving policy

- A local time that does not exist is skipped. Paris `30 2 * * *` has no occurrence
  on March 29, 2026, when the clock jumps from 02:00 to 03:00.
- A repeated local time has two occurrences with distinct UTC identities. On
  October 25, 2026, Paris 02:30 occurs at 00:30Z and again at 01:30Z.
- Non-hour changes and skipped dates use the same rule. This includes Lord Howe's
  half-hour changes and Samoa's skipped December 30, 2011.
- `overlap: :forbid` skips the second occurrence if the preceding workflow remains
  unresolved, and `:buffer_one` or `:cancel_other` start it after the first
  ([overlap](#overlap)). `:allow` permits both. DST policy never bypasses overlap
  or authority.

These policies are fixed. There is no implicit move to a later local time or
configurable choice of the first/second repeated occurrence.

`start_at_unix_ms` is an inclusive absolute lower bound. Calendar fields refer to
local time; offsets are applied before matching them. Dates are bounded to the
existing 1970–2199 UTC horizon. Cron supports numbers, wildcards, ranges, lists and
steps with the existing day-of-month/day-of-week semantics. Fixed intervals still
require `timezone: "UTC"` and measure elapsed milliseconds; a 24-hour interval is
not a daily local-time calendar.

## Overlap

`overlap` decides what happens to an occurrence that is due while the schedule's
previous run has not finished:

| Policy | The occurrence |
| --- | --- |
| `allow` (default) | starts anyway, beside the previous run |
| `forbid` | is skipped (recorded `skipped`, reason `overlap`) |
| `buffer_one` | waits (recorded `buffered`) and starts when the previous run finishes |
| `cancel_other` | waits, and the previous run is cancelled so it starts soon |

At most one occurrence waits: a newer due occurrence replaces it, and the replaced
one is recorded `skipped` with reason `superseded` and `superseded_by` (its
sequence). The schedule's projection reports the waiting one as
`buffered_sequence`. A started waiting occurrence records `released_at_unix_ms`,
and under `cancel_other` the run it cancelled (`cancelled_workflow_id`).
`cancel_other` cancels as the schedule's owner and needs its `cancel` authority
for that run; without it the occurrence simply waits. Pausing the schedule drops
a waiting occurrence (`skipped`, reason `paused`), so a paused schedule starts
nothing by itself. Under every policy but `allow`, a manual trigger is refused
with `schedule_overlap` while the previous run is unfinished, backfilled slots
wait for it, and a suspended previous run counts as unfinished.

## Catch-up and restart

The persisted cursor advances through UTC occurrences in increasing order.
`coalesce` creates only the latest due occurrence and counts older due occurrences
as missed. `skip` additionally skips the latest occurrence when its lateness exceeds
`misfire_grace_ms` (strictly less than 60,000 for cron). A nonexistent local time is
not a due occurrence and does not increase the missed count. Both sides of a repeated
time count if both are due. Manual triggers do not move this cursor.

Pause/resume, restart and forward clock jumps use the same bounded catch-up policy.
Backward jumps do not revisit consumed slots. Catch-up counts constant-offset
calendar ranges; it does not iterate through every missed minute or dispatch every
missed workflow. Existing intent/acknowledgement recovery and permission checks
remain in effect. At the end of the supported calendar the schedule disables itself.

## Backfill

Catch-up runs at most the latest missed slot. To run every slot of a past range,
for example to rebuild reports after an outage or to fill history for a new
schedule, backfill it:

```elixir
{:ok, schedule} = Loom.schedule(instance, context, "paris-daily")
{:ok, receipt} = Loom.backfill_schedule(instance, context,
  Loom.Schedule.backfill(schedule, "rebuild-october", from_ms, until_ms, "Rebuild October reports"))
# receipt: slots, first_slot_unix_ms, last_slot_unix_ms
```

Every slot of the schedule's cadence in `[start_at_unix_ms, end_before_unix_ms)`
becomes an occurrence of kind `backfill`, at most 1,000 per command, and at most 8
backfill commands can be queued per schedule. The range must have ended
(`backfill_in_future`), contain a slot (`backfill_empty`) and fit
(`backfill_too_large`); slots before the schedule's `start_at_unix_ms` do not
exist. Backfill works while the schedule is paused and does not move its cursor.

Slots start oldest first. Under any `overlap` but `allow` each waits until the previous
run of the schedule has finished (it is not skipped); otherwise up to 10 start per
scheduler pass, about every second. Each occurrence's identity derives from the
command and slot, so a restart neither loses nor repeats one. The schedule's
projection lists queued backfills (`backfill`: `command_id`, `queued_slots`,
`total_slots`, `next_slot_unix_ms`). HTTP: `POST /v1/schedules/:id/backfill` with
`command_id`, `expected_revision`, `start_at_unix_ms`, `end_before_unix_ms`,
`reason`. It requires `manage_schedules`.

### The slot a run serves

Every run a schedule starts (scheduled, manual or backfilled) records its slot as
`schedule: %{schedule_id, occurrence_id, kind, scheduled_for_unix_ms}` in its
projection and in each operation envelope (`ctx.schedule` in the JavaScript and
Python SDKs, `c.Envelope.Schedule` in Go, `envelope.schedule` in Elixir), so a
backfilled report knows which day it is for. Manual runs have no
`scheduled_for_unix_ms`.

## Timezone rules and upgrades

Loom bundles IANA tzdb **2026c**, with 598 names/aliases. Runtime scheduling needs no
network, system timezone database, Python or timezone environment variable. Every
new schedule retains its offset periods and database version in its durable record.
The schedule projection exposes `timezone_database`, `dst_gap: "skip"` and
`dst_fold: "both"`. Existing UTC schedules remain compatible.

A tzdb update changes the rules available to **new** schedules. Existing schedules
retain their original calendar across updates, restart and backup/restore. To adopt
new legal timezone rules, pause the old schedule, review and create a new schedule
ID with an explicit UTC start. Its previous occurrence history stays available.

PostgreSQL schema **15** fences binaries that would interpret timezone cron as UTC.
Stop old coordinators, back up, run the explicit migration, and start the new binary.
The migration does not rewrite existing schedules. Old binaries reject the upgraded
database; rollback requires the matching pre-upgrade backup and the normal external
effect reconciliation. See [Compose upgrades](getting-started.md).

The bundled data derives from the public-domain
[IANA timezone database](https://data.iana.org/time-zones/tz-link.html).
Maintainers regenerate it explicitly with `python3 scripts/generate_timezones.py`
against a reviewed installed tzdb. The generator uses tzcode `zdump` and independently
checks every extracted offset boundary with Python `zoneinfo`. Its gzip output is
deterministic. Commit the reviewed data and rerun the focused qualification; normal
builds consume the committed artifact.

Validation and measured evidence are recorded in
[batch 2](archive/design/timezone-batch2.md).
