# HTTP application API v1

This reference covers the implemented application surface. The
[coverage ledger](../../docs/internal/design/service-api-coverage.md) distinguishes
it from planned operator and worker APIs. Setup and command bodies are in the
[package guide](README.md). No endpoint here bypasses native authorization.

## Wire and compatibility conventions

- `/v1` selects the wire contract. JSON replies use string keys and native result
  projections, including `schema_version: 1` where supplied by the engine. Native
  `:null` values become JSON `null`, not the string `"null"`.
- Authentication resolves one trusted application/tenant/resource scope per
  credential. All reads recheck the corresponding native action; list membership
  and cursor possession confer no access. Query fields cannot select trusted scope.
- Application workflow access grants no instance-wide administration or worker
  authority. Operator and worker routes/delegation are not implemented by this batch.
  Production hosts must provide action-specific policies, not an allow-all policy.
- GET options are URL-encoded parameters. `session` and `types` contain one JSON
  value each; the client encodes maps/lists automatically. Booleans are exactly `true`/`false`,
  integers are unsigned decimal JSON-safe values, and enum names use the spellings
  below. Unknown/duplicate names, malformed percent encoding and array-style names
  are rejected. The query decoder accepts at most 8192 bytes; the HTTP server may
  impose a smaller total request-target limit before routing.
- POST schemas reject unknown/missing fields, including declared nested objects;
  POST URLs accept no query parameters. Client commands use stable
  IDs and exact reviewed revisions/evidence. Neither the server nor client replaces
  stale revisions or creates fresh command identities after a transport failure.
- Clients must tolerate additional response fields, but treat unknown error codes
  as errors. Incompatible field/identity changes require a new API major version.
  New optional request fields must be explicitly supported by the target server;
  this initial release has no capability-negotiation endpoint.
- Queries are observations of current authorized state, not immutable snapshots.
  Preserve freshness, unknown/omitted coverage and cursor-expiry fields. Do not infer
  execution success, zero usage or stopped workers from missing evidence.

## Implemented reads

| Client method | GET route | Native SDK call |
| --- | --- | --- |
| `list(client, options)` | `/v1/runs` | `Loom.list/3` |
| `get(client, run)` | `/v1/runs/:run` | `Loom.get/3` |
| `events(client, run, options)` | `/v1/runs/:run/events` | `Loom.events/4` |
| `attempts(client, run, options)` | `/v1/runs/:run/attempts` | `Loom.attempts/4` |
| `attempt(client, run, step, attempt)` | `/v1/runs/:run/steps/:step/attempts/:attempt` | `Loom.attempt/5` |
| `activity(client, run, step, attempt, options)` | `/v1/runs/:run/steps/:step/attempts/:attempt/activity` | `Loom.activity/6` |
| `spans(client, run, step, attempt, options)` | `/v1/runs/:run/steps/:step/attempts/:attempt/spans` | `Loom.spans/6` |
| `child_runs(client, run, step, attempt, options)` | `/v1/runs/:run/steps/:step/attempts/:attempt/child-runs` | `Loom.child_runs/6` |
| `sessions(client, options)` | `/v1/sessions` | `Loom.sessions/3` |
| `aggregate(client, options)` | `/v1/run-aggregates` | `Loom.aggregate/3` |
| `history(client, options)` | `/v1/run-history` | `Loom.history/3` |
| `attention(client, options)` | `/v1/attention` | `Loom.attention/3` |
| `event_feed(client, options)` | `/v1/events` | `Loom.event_feed/3` |
| `scheduled_runs(client, options)` | `/v1/scheduled-runs` | `Loom.scheduled_runs/3` |
| `bulk_result(client, command)` | `/v1/bulk-commands/:command` | `Loom.bulk_result/3` |
| `schedule(client, id)` | `/v1/schedules/:id` | `Loom.schedule/3` |
| `schedules(client, options)` | `/v1/schedules` | `Loom.schedules/3` |
| `schedule_history(client, id, options)` | `/v1/schedules/:id/history` | `Loom.schedule_history/4` |
| `schedule_result(client, command)` | `/v1/schedule-commands/:command` | `Loom.schedule_result/3` |

`get` and `attempt` accept no query parameters. Attempt identity includes the run,
step and attempt; a real attempt presented under the wrong run/step returns 404.
Reads never dispatch work or alter workflow outcomes. Child reads expose existing
declared relationships; remote child submission/join execution is separate work.

### Run listing

| Option | Type/bound | Default or behavior |
| --- | --- | --- |
| `limit` | Integer 1–100 | 50 |
| `after_id` | Text, at most 256 bytes | Empty; ascending workflow-ID order |
| `order` | `workflow_id` or `created_desc` | `workflow_id` |
| `cursor` | Text, at most 1024 bytes | Empty; opaque cursor for `created_desc` |
| `search` | Text, at most 256 bytes | Native search filter |
| `status` | `running`, `waiting_for_approval`, `cancelling`, `completed`, `failed`, `rejected`, `cancelled`, `suspended` | All readable statuses |
| `created_from_unix_ms`, `created_before_unix_ms` | Integer 0–9007199254740991 | Supply both; half-open range, start before end |
| `scan_limit` | Integer 1–200000 | 10000; bounds candidates before filtering |
| `include_execution` | Boolean | false |
| `execution_scan_limit` | Integer 1–200000 | 10000 |
| `include_usage` | Boolean | false |
| `attempt_scan_limit` | Integer 1–200000 | 10000 |
| `include_contributors` | Boolean | false; contributor pages accompany usage |
| `contributor_limit` | Integer 1–100 | 25 |
| `contributor_cursor` | Text, at most 1024 bytes | Empty |

Replies include `workflows`, `next_cursor`, `has_more` and `aggregate`. For ID order,
pass `next_cursor` back as `after_id`. For newest-first order, pass it as `cursor`
with the original filters. Stop when `has_more` is false. Reusing a newest-first
cursor with different scope or filters returns `invalid_cursor` (422).

Both collection `list` and per-run `read` permission apply. Hidden runs are absent
from summaries and aggregates. Optional execution/usage projections preserve their
own availability/freshness/coverage statuses; unknown usage remains unknown. Shared
capacity observations additionally require their existing administrative permission.
A query limit error is not a successful partial total. See the
[SDK contract](../loom_elixir/lib/loom.ex) for contributor snapshot semantics.

### Discovery and summaries

All six discovery routes require current `list` and per-run `read` authority.
Opaque cursors belong to their original route, scope, caller and filter set.
Never interpret a scan-limit failure as a successful partial count.

| Method | Options and bounds | Projection |
| --- | --- | --- |
| `sessions` | `session` optional JSON object with `namespace` and `id` (nonempty text, each ≤256 bytes); `cursor` ≤1024 bytes; `limit` 1–100, default 20; `scan_limit` 1–10000 | `sessions` or, for a specified session, `workflows`; readable totals and freshness |
| `aggregate` | Required `created_from_unix_ms` and `created_before_unix_ms`; all list options except `after_id`, `limit`, `order`, `cursor` | Counts and requested usage/execution projections over the complete readable cohort |
| `history` | Required `from_unix_ms`, `before_unix_ms`, `bucket_ms`; optional `search`, `status`, `scan_limit` as for list | Terminal runs bucketed by finish time; at most 120 half-open buckets, explicit unknown timing coverage |
| `attention` | `kind`: `all`, `approval_needed`, `outcome_unknown`, `recovery_required`, `cleanup_unconfirmed`, `capacity_blocked`, `budget_blocked`; `cursor` ≤1024 bytes; `limit` 1–100, default 20; `scan_limit`, `attempt_scan_limit` 1–10000 | Readable issues and counts; classification confers no command authority |
| `event_feed`, `scheduled_runs` | `cursor` ≤1024 bytes; `limit` 1–100, default 20; `search`, `type` ≤256 bytes; `scan_limit`, `event_scan_limit` 1–10000 | `entries`, counts and cursor metadata from retained evidence |

Session membership is declared by the product, not inferred. `submit` accepts an
optional `session: {"namespace":"chat","id":"conversation"}` and separately checks
`correlate_session` authority. Session identity contributes to submission replay
identity. A session with no readable members returns 404. Its cursor binds retained
revisions; changed evidence or visibility can return `stale_cursor` (409).

`scheduled_runs` observes delayed run work such as scheduled retries; recurring
templates are queried through `schedules`. `event_feed` queries across readable runs;
per-run `events` additionally accepts `types`, a JSON array of 1–16 nonempty type
names, each at most 256 bytes. Event filtering preserves durable sequence cursors
for both JSON and bounded SSE replay. Keep filters fixed when continuing a feed.

### Attempts and execution evidence

Attempt history accepts `limit` (1–100, default 40), `cursor` (up to 1024 bytes),
`include_waits` (boolean, default false) and `attempt_scan_limit` (1–10000,
default 10000). Replies contain `rows`, `total_rows`, `total_attempts`, timing
coverage and opaque `next_cursor`/`previous_cursor`; a terminal cursor is null.
Keep page size and wait mode fixed when replaying cursors. Changed membership
returns `stale_cursor` (409); an invalid or differently bound cursor returns 422.

`attempt` returns bounded input/output/log evidence and existing measurement,
attribution and accounting projections. It does not expose private receipt bodies
or invent provider usage. Host capture/redaction remains authoritative.

`activity`, `spans` and `child_runs` accept `after_sequence` (default 0) and `limit`
(1–64, default 64). Use each page's `next_cursor` only for the same run/step/attempt
and evidence kind. Responses preserve their native coverage/retention/ahead-cursor
flags; an empty page is not proof that no activity occurred.

Activity entries are retained redacted records. Spans are explicit model/tool
observations, not billing receipts. Child runs recheck each child's read authority;
an inaccessible child retains only its ordinal and `availability: "unavailable"`,
withholding its identity and content.

## Recovery commands

The following methods take `(client, run_id, command)` and use POST. Bodies contain
`command_id` and the exact reviewed `expected_revision`; the run identity comes
only from the path. Do not include native `schema_version`, `workflow_id` or context.
Identifiers are nonempty strings of at most 256 bytes. Revisions are nonnegative
JSON-safe integers. Each route checks its corresponding native action, also on replay.

| Method / route suffix under `/v1/runs/:run` | Additional required fields | Meaning |
| --- | --- | --- |
| `retry` / `/retry` | `step_id`, `attempt_id` | Explicit retry using verified retry-safety evidence |
| `reconcile` / `/reconcile` | `step_id`, `attempt_id` | Request authoritative inspection; does not resume execution |
| `cancel_effect` / `/cancel-effect` | `step_id`, `attempt_id` | Ask the operation adapter to stop an external effect; acceptance is not cleanup proof |
| `resume` / `/resume` | None | Explicitly continue a run after its recovery preconditions are satisfied |
| `schedule_retry` / `/schedule-retry` | `step_id`, `attempt_id`, `not_before_unix_ms` | Record one delayed retry intent; absolute positive JSON-safe UTC milliseconds |
| `cancel_retry` / `/cancel-retry` | `schedule_command_id` | Cancel the referenced delayed retry intent |

Inspect `get` and its `continuation` projection to discover eligibility and the
current revision. Commands preserve the original run deadline, limits and effect
safety. Neither a fresh command ID nor a later revision bypasses retry eligibility.
Identical replay returns the recorded receipt; it does not rearm a cancelled delay
or repeat an already accepted inspection/cancellation. Inspect subsequent state to
learn asynchronous outcomes. Initial submit/cancel/gate body examples remain in the
[package guide](README.md).

## Bulk controls

`bulk_cancel(client, command)` and `bulk_retry(client, command)` POST to
`/v1/bulk/cancel` and `/v1/bulk/retry`. Both require `command_id`, `reason` (text,
at most 4096 bytes) and `targets` (1–20 distinct explicit targets):

```json
{"command_id":"cancel-batch-1","reason":"Reviewed cancellation","targets":[
  {"workflow_id":"wf-...","expected_revision":12}
]}
```

Retry targets additionally require `step_id` and `attempt_id`. Unknown fields in
targets are rejected. The engine checks `bulk_cancel`/`bulk_retry`, then each item's
normal command authority and reviewed revision. A batch is not an atomic transaction:
`results` and `counts` distinguish `accepted`, `rejected`, `pending` and `withheld`.
Current per-run read authority determines which outcomes are visible. A target's
submitted identity may remain in a withheld row; its outcome is hidden.

Target order does not change identity. Changing the target set, reason, operation or
reviewed evidence under an existing command ID conflicts. Receipts bind the original
actor and exact scope. `bulk_result` requires `read_bulk`; another actor receives 404.
Receipt reads are passive. Explicitly resubmit the identical command to advance
pending items; neither reading a receipt nor restarting the service drives a batch.

## Recurring schedules

Schedules are immutable workflow/input templates referencing trusted registration.
Their execution uses the existing bounded native UTC interval/cron scheduler. This
does not add local-timezone/DST scheduling, remote-worker execution or overlap policy.

| Method | POST route | Required body |
| --- | --- | --- |
| `create_schedule(client, command)` | `/v1/schedules` | `command_id`, `schedule_id`, `workflow`, `version`, `input`, `reason`, `start_at_unix_ms`, `timezone`, `misfire`, `misfire_grace_ms`, `enabled`, exactly one of `interval_ms` / `cron` |
| `set_schedule(client, id, command)` | `/v1/schedules/:id/set` | `command_id`, `expected_revision`, `enabled`, `reason` |
| `trigger_schedule(client, id, command)` | `/v1/schedules/:id/trigger` | `command_id`, `expected_revision`, `reason` |

`workflow`/`version` must be allowlisted for the principal and registered by the host;
the API accepts no executable definition. `input` is bounded JSON, preserving nulls.
`timezone` must be `"UTC"`; `enabled` is a boolean; `misfire` is `"skip"` or
`"coalesce"`. `interval_ms` is 1000–31536000000; `cron` is the engine's five-field
UTC expression (≤256 bytes). `start_at_unix_ms` is a positive JSON-safe integer;
`misfire_grace_ms` is 0–31535999999, subject to native schedule validation. `reason`
is text ≤4096 bytes. The current engine bounds stored templates at 128 per instance.

Creation and changes require `manage_schedules`; manual triggers require
`trigger_schedule`. Automatic occurrences check current `run_schedule` and submission
authority through the host's native policy using retained creator context. The policy
must resolve retained `authority_ref` against current grants; HTTP authentication is
not rerun by the scheduler. Creation's workflow allowlist check alone cannot enforce
later revocation. Hosts must retain immutable registered operations/versions required
by stored templates.

`set_schedule` changes enabled state with an exact revision; it does not replace the
template or cancel already submitted workflows. A manual trigger can fire a paused
template without enabling its timer. Occurrences have stable submission identities
and separate history statuses such as `accepted`, `blocked`, `skipped` or `pending`.
An accepted schedule command is not proof of a completed workflow. Read occurrence
history and then the referenced run.

Schedule reads require `read_schedule`; listing additionally requires `list_schedules`.
`schedule` accepts no query parameters.
`schedules` accepts `after_id` (≤256 bytes, default empty) and `limit` (1–100,
default 50), returning `schedules`, `next_cursor` and `has_more`. Pass `next_cursor`
back as `after_id`. `schedule_history` accepts `after_sequence` (default 0) and
`limit` (1–100, default 50), returning `occurrences` and sequence cursor metadata.
`schedule_result` accepts no options and returns the original actor's command
receipt under current read authority; a different actor or scope receives 404.
Replay of create/set/trigger still requires the command's current permission.

## Errors

Errors are `{"schema_version":1,"error":{"code":"..."}}`. Validation errors may
add a bounded `path` array and scalar `reason`. Event cursor errors can include
`oldest_cursor` and `latest_cursor`. Arbitrary native diagnostics, exception terms,
policy details and unknown submitted field names are not reflected in responses.

| HTTP status | Meaning/examples |
| --- | --- |
| 401 | Missing/invalid credential; `WWW-Authenticate: Bearer` |
| 403 | Authenticated caller lacks the required native action |
| 404 | Run/attempt not found in the trusted scope; wrong run/step binding |
| 409 | `idempotency_conflict`, `stale_revision`, `stale_cursor`, `cursor_expired`, `cursor_ahead` |
| 413 / 415 | Oversized POST body / unsupported POST media type |
| 422 | `invalid_request`, `invalid_input`, `invalid_cursor`, `query_limit_exceeded`, other rejected native requests |
| 503 | Instance unavailable or restarting |

For cursor recovery, read the current snapshot and deliberately restart the
applicable query. Do not silently skip retained-history gaps. An HTTP timeout on a
command leaves its outcome unknown; replay the identical command and scope.
