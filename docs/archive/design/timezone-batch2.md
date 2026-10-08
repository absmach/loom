# Batch 2 — timezone scheduling

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: **implemented and qualified for the existing single-coordinator profile**.
This closes the second of the owner's four agreed release batches. Batch 3 is HA
and scale; batch 1's independent model trials remain an explicitly separate gate.

## Delivered behavior

Numeric five-field cron schedules accept bundled IANA names. Missing local times
are skipped; repeated times produce both UTC occurrences. Constant-offset calendar
ranges preserve exact catch-up counts through folds, gaps, non-hour changes and
skipped dates without enumerating every missed minute. Fixed UTC intervals retain
their elapsed-time behavior.

Each schedule persists its rule periods and tzdb version. Cold recovery retains the
calendar, UTC cursor and occurrence identity. UTC records predating this batch need
no rewrite. A non-UTC record without retained rules fails initialization. New schema
15 prevents old binaries from treating the calendar as UTC; the forward-only marker
migration leaves schedule payloads unchanged.

The SDK's `cron/6`, `next_cron/3` and `timezones/0`, independent HTTP client,
generated CLI/MCP request schema and dashboard form expose the same timezone.
Queries report timezone rules version and DST policy. The dashboard displays the
calendar timezone while keeping instants explicitly UTC. The public contract and
upgrade instructions are in [Timezone scheduling](../../scheduling.md).

## Focused acceptance

Reproduce with:

```sh
python3 scripts/check_timezone_schedules.py --output /tmp/loom-timezone-qualification
```

The runner owns and cleans up a unique PostgreSQL fixture. It neither migrates nor
restarts the user's existing Compose stack. Retained evidence is in
[batch2 qualification](../../internal/qualification/batch2/integration-report.json).

- 11 native calendar tests: Paris/New York gaps and folds, Lord Howe's half-hour
  change, Kathmandu's quarter-hour offset, Samoa's skipped date, 100-year catch-up,
  skip grace, backward cursor replay, rule serialization and date-range boundaries.
- 4 SDK schedule tests, including real recovery-owner restart, separate fold
  identities and overlap prevention.
- 11 HTTP/control tests passed, with 1 pre-existing PostgreSQL-specific exclusion;
  the new case crosses the independent HTTP client and validates unknown zones.
- 16 dashboard schedule tests passed against PostgreSQL, including timezone review,
  creation and subsequent display.
- Two cold VMs against the same PostgreSQL database verified migration 14 → 15,
  retained rules/cursors, distinct fold workflow identities, overlap skips,
  paused-schedule catch-up, skip counts and repeated discovery without duplicates.
- Architecture boundaries and whitespace checks passed.

The first run found one incorrect test expectation (400 instead of the API's
existing 422 for invalid timezone input). The assertion was corrected; its report
is retained as [initial-report.json](../../internal/qualification/batch2/initial-report.json).
The integration run then passed and removed its owned containers and data.
A subsequent endpoint correction permits the local calendar to enter January 1,
2200 while retaining the UTC horizon; all 11 native calendar tests passed again,
including positive-offset endpoint coverage. The final source fingerprint and
this scoped validation delta are in
[final-checks.json](../../internal/qualification/batch2/final-checks.json).

The committed tzdb 2026c artifact includes 598 names/aliases and 93,801 offset
periods, independently checked at each extracted transition against Python
`zoneinfo`. Runtime has no OS-tzdb or network dependency. Updating the bundle affects
new schedules only; existing schedules adopt new legal rules through explicit
replacement, preserving their historical identity.

Existing timer precision, 128-schedule limit, 16-schedule batches and single-owner
support remain. There are no configurable gap/fold policies, implicit timezone-rule
updates or new HA claims in this batch.
