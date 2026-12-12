# HTTP application and administration API v1

This reference covers application, administration, worker, lifecycle and authoring
APIs. Setup is in the [package guide](README.md); the
[OpenAPI 3.1 document](priv/openapi.json) is the complete route and request-schema
catalogue. No endpoint bypasses native authorization. Two client subscription
consumers build on existing read routes. Check the machine catalogue with
`python3 scripts/generate_service_openapi.py --check`.
Response projections are deliberately extensible objects; the contracts below and
the public SDK describe their native evidence/coverage fields. The specification
does not promise that generated clients can infer every projection's concrete type.

## Wire and compatibility conventions

- `/v1` selects the wire contract. JSON replies use string keys and native result
  projections, including `schema_version: 1` where supplied by the engine. Native
  `:null` values become JSON `null`, not the string `"null"`.
- Authentication resolves one trusted application/tenant/resource scope per
  credential. All reads recheck the corresponding native action; list membership
  and cursor possession confer no access. Query fields cannot select trusted scope.
- Sensitive administration/reporting routes additionally require explicit service
  roles supplied by the credential resolver. Worker-only credentials use the separate
  worker routes described below and cannot call application routes.
  Production hosts must provide action-specific policies, not an allow-all policy.
- GET options are URL-encoded parameters. `session`, `types` and `metrics` contain one JSON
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
  check `GET /v1/capabilities` before depending on additions. Older servers can
  return 404; callers must explicitly choose a compatible fallback or fail.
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
declared relationships; child submission is described below. Child joins and remote
worker execution remain separate work.

### Run replay

`POST /v1/runs/:run/replay` with `command_id` and optional `input` and `host_run_id`
(`Loom.Client.replay/3`, `Loom.replay/3`) submits the recorded run's definition again
as a new run, with the original input unless one is given; priority, tags and session
carry over and the new run reports `replayed_from`. It needs read access to the
original and submit authority; the same `command_id` returns the same run.

### Resolve a stuck step

`POST /v1/runs/:run/resolve-step` with `command_id`, `step_id`, `outcome`
(`"completed"` or `"skipped"`), optional `output` (JSON) and `expected_revision`, and
a nonblank `reason` completes or skips a step that waits with no attempt running
(a wait, sleep, join, or a journaled step yielded at one); its dependents proceed.
Errors: `step_not_resolvable` and `unknown_step` (422), `workflow_not_active` (422)
for a finished run, `output_limit_exceeded` (422). See
[completing or skipping a stuck step](../../docs/execution-primitives.md#completing-or-skipping-a-stuck-step).

### Move a step's timer

`POST /v1/runs/:run/reschedule` with `command_id`, `step_id`, exactly one of
`wake_at_unix_ms` and `delay_ms` (0: now), a nonblank `reason` and optional
`expected_revision` moves the timer of a step that sleeps or waits (a sleep or wait
step, or a journaled step yielded at a sleep, wait, question, receive, event wait,
rate limit, circuit breaker or retry backoff). The time is clamped to between now
and the run's deadline and returned as `deadline_unix_ms`; when it comes, the step
wakes or times out as it would have. Errors: `step_not_waiting` and `unknown_step`
(422), `workflow_not_active` (422) for a finished run. See
[moving a step's timer](../../docs/execution-primitives.md#moving-a-steps-timer).

### Score a run

`POST /v1/runs/:run/scores` with `score_id`, `name`, a number `value` and optional
`comment` (1 KiB) scores a run in any status (`score_run`); the same `score_id`
with the same content returns the same score, other content 409
`idempotency_conflict`, and a run's 65th score 409 `score_limit_reached`. Runs list
theirs as `scores`. `GET /v1/scores` (`observe_scores`) with optional `workflow`,
`worker_build` and `name` returns `scores`: `count`, `average`, `min`, `max` and
`last_at_unix_ms` per workflow, worker build and score name. A worker scores its own
run with `journal_begin` kind `score` (`name`, `value`, optional `comment`). See
[run scores](../../docs/execution-primitives.md#run-scores).

### Answer a question

`POST /v1/runs/:run/answers` with `command_id`, `step_id`, optional `key` and
`expected_revision`, and `answer` (JSON) answers a question a journaled step asked
(journal kind `ask`, listed in the run's `questions`). Errors:
`answer_schema_mismatch`, `question_not_waiting`, `wait_expired`, `unknown_step`,
`output_limit_exceeded` and `workflow_not_active` (all 422). See
[asking a person from agent code](../../docs/execution-primitives.md#asking-a-person-from-agent-code).

### Run rewind

`POST /v1/runs/:run/rewind` with `command_id`, `step_id` and optional `host_run_id`,
`journal` (`"reuse"`, the default, or `"fresh"`) and `step_inputs` (1–32
`{"step_id", "input"}`: corrected inputs for operation, service, child or map steps,
each of which also runs again with its dependents; `rewound_from.corrected_inputs`
names them)
(`Loom.Client.rewind/3`, `Loom.rewind/3`) runs a finished run again from one step, as
a new run: the step and every step after it run again, and every other step that
completed or was skipped keeps its recorded result without executing. Journaled
steps that run again reuse their recorded calls whose input is unchanged. The reply
lists `reused_steps` and `rerun_steps`; the new run reports `rewound_from` and marks
reused steps `reused: true`. See
[Rewind](../../docs/execution-primitives.md#rewind-from-a-step). Errors:
`run_not_finished` (409) for an active or suspended run (unless `allow_active: true`),
`step_still_running` (409, with `steps`) when a forked active run has a running step
outside the part that runs again, `unknown_step` (422),
`step_input_not_supported` (422) for a step without an input, and
`idempotency_conflict` (409) when the `command_id` was used with another step or
other corrections.

`allow_active: true` also forks a run that is still active; `POST /v1/runs/:run/fork`
(`Loom.Client.fork/3`, `Loom.fork/3`) is the same with it set. The new run's
`rewound_from` then has `forked_at_unix_ms`, and its journaled steps copy the calls
recorded by then. See [Forking a run](../../docs/execution-primitives.md#forking-a-run-that-is-still-active).

### Waitpoint tokens

`POST /v1/waitpoints/:token` with `{"value": <JSON>}` completes a waitpoint token
created by a journaled step and needs no credential: the token is the authority.
It returns 200 `{completed: true}`, 404 `waitpoint_not_found`, 422 `signal_not_waiting`
when the step is not waiting yet, or 409 `idempotency_conflict` when the token was
already used with another value (the same value returns the first reply). With `"wait_ms"` (0–60000) a token
completed before its step waits is held until it does. See
[execution primitives](../../docs/execution-primitives.md#waitpoint-tokens).

### Run inbox

`POST /v1/runs/:run/messages` with `{"message_id": <id>, "value": <JSON>}` queues a
message for a journaled step to receive (journal kind `receive` with `timeout_ms`),
whether or not the step waits at the time, and wakes it if it does. It needs
`signal` authority and returns `{workflow_id, message_id, sequence}`; the same
`message_id` and value returns the same sequence. Errors: 409 `idempotency_conflict`
or `inbox_full` (1,000 messages per run), 422 `workflow_not_active` for a finished
run. See [execution primitives](../../docs/execution-primitives.md#run-inbox-messages-for-agent-sessions).

`POST /v1/runs/:run/queries` (`query(client, id, body)`) asks the code of the run's
running step: `{"name", "args"?, "timeout_ms"?}` returns `{"result"}`, or 409
`query_unavailable`, 404 `unknown_query`, 422 `query_failed`, 504 `query_timeout`.
Workers poll `POST /v1/worker/queries` (`{"attempts": [identity…], "wait_ms"}`) and
answer `POST /v1/worker/query_answer` (identity, `query_id`, `result` or `error`).
See [queries](../../docs/execution-primitives.md#queries).

`POST /v1/runs/message-with-start` (`message_with_start(client, body)`) takes the
submit body without `command_id`, plus `key`, `message_id` and `value`. It messages
the active run started under that key, or starts generation + 1 and queues the
message for it, and returns `workflow_id`, `generation`, `started` and `sequence`.
See [message-with-start](../../docs/execution-primitives.md#message-with-start).

### Run metadata

`POST /v1/runs/:run/metadata` with `{"updates": [{"op": "set", "key": k, "value": v} |
{"op": "delete", "key": k}]}` (1–32, applied in order, atomically) updates the run's
metadata object and returns it; the run projection reports it as `metadata`. Workers
send the same updates to `POST /v1/worker/metadata` for a started attempt. It needs
`signal` authority; 409 `metadata_limit_reached` beyond 64 keys or 64 KiB, 422
`workflow_not_active` for a finished run. See
[execution primitives](../../docs/execution-primitives.md#run-metadata).

### Idempotency window

A submission's `command_id` returns the same run when it is repeated, forever by
default. With `idempotency_window_ms` (1,000 ms to 365 days) it does so only for
that long after the run was created: within the window the same body returns the
run and a different body is 409 `idempotency_conflict`; after it, the same
`command_id` starts a new run. Runs report `idempotency_expires_at_unix_ms` (null
without a window). A windowed `command_id` and the same one without a window are
separate identities.

### Delayed start

A submission with `start_at_unix_ms` (a UTC instant) or `delay_ms` (1 ms to one
year from submission; not both, 422 otherwise) is stored `held` and starts
nothing until then; runs report `start_at_unix_ms` (null without one). At that
time it is admitted as if submitted then: a paused definition holds it, flow
control queues it by its key, otherwise it starts, its deadline counted from that
start. `ttl_ms` counts from the start time. Cancel works while it waits, and a
start time already past starts it at once. List waiting runs with `status=held`.
For a recurring or calendar start, use a schedule instead.

### Run TTL

A submission may carry `ttl_ms` (1,000 ms to 30 days). If the run is still held,
queued by flow control or by a definition pause, that long after submission, it is
cancelled as expired: the projection reports `expired: true`, and the run's history
records `workflow_hold_expired` with reason `ttl_expired`. Every run reports
`expires_at_unix_ms` (null without a TTL). A run that has started is not affected;
bound a step waiting for a worker with its `timeout_ms` instead.

### Run listing

Submissions may carry `tags`: 1–16 strings of at most 64 bytes, such as
`"customer:acme"`. Run projections report them, and `GET /v1/runs?tag=customer:acme`
lists only runs with that tag (combined with the other filters, before paging).
`where`, a JSON array of up to 8 conditions on paths rooted at `metadata` or
`input` (for example `where=[{"path":["metadata","stage"],"equals":"review"}]`,
URL-encoded), keeps only runs matching all of them, on `/v1/runs` and
`/v1/run-aggregates`; see
[searching runs](../../docs/execution-primitives.md#searching-runs-by-metadata-and-input).

| Option | Type/bound | Default or behavior |
| --- | --- | --- |
| `limit` | Integer 1–100 | 50 |
| `after_id` | Text, at most 256 bytes | Empty; ascending workflow-ID order |
| `order` | `workflow_id` or `created_desc` | `workflow_id` |
| `totals` | Boolean | true; `false` reads only the page, newest first |
| `cursor` | Text, at most 1024 bytes | Empty; opaque cursor for `created_desc` |
| `search` | Text, at most 256 bytes | Native search filter (name, host run ID or workflow ID) |
| `name` | Definition name | Any; only runs of exactly that definition |
| `status` | `running`, `waiting_for_approval`, `paused`, `cancelling`, `completed`, `failed`, `rejected`, `cancelled`, `suspended`, `held` | All readable statuses |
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

With totals, a list reads every run in its creation range, and more than `scan_limit`
runs are refused (`query_limit_exceeded`). Use `totals=false` to page through any
number of runs: `aggregate` is `null`, the order is newest first, and a page takes the
same time however many runs are kept. With a filter that few runs match, a page ends
once `scan_limit` runs were read: it may be short or empty while `has_more` is true;
go on with `next_cursor`.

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
| `event_feed`, `scheduled_runs` | `cursor` ≤1024 bytes; `limit` 1–100, default 20; `search`, `type` ≤256 bytes; `scan_limit` (runs of the scope), `event_scan_limit` (event records read in full besides the page) 1–10000 | `entries`, counts and cursor metadata from retained evidence |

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
| `pause` / `/pause` | `reason` (`expected_revision` optional) | [Pause the run](../../docs/execution-primitives.md#pausing-a-run): no new attempt starts and a running journaled step stops at its next call; `409 run_paused` if it already is |
| `set_breakpoints` / `/breakpoints` | `command_id`, `breakpoints` (0–16 of `{step_id, key_prefix?}`; `expected_revision` optional) | Replace [the run's breakpoints](../../docs/execution-primitives.md#breakpoints), where it pauses by itself; `422 unknown_step` for a step not in the run. Submissions take `breakpoints` too |
| `unpause` / `/unpause` | `reason` (`expected_revision` optional) | Resume a paused run; `409 run_not_paused` otherwise |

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

### Bulk actions on a search

`bulk_select(client, command)` POSTs to `/v1/bulk/select`: `command_id`, nonblank
`reason`, `operation` (`cancel`, `pause`, `unpause`, `resume`, `retry`, `rewind` or
`message`) and `selection`, an object of the run list filters (`status`, `name`,
`tag`, `search`, `where` as a JSON array, `worker_build`, `created_from_unix_ms` with
`created_before_unix_ms`, `scan_limit`), at least one (`empty_selection`, 422).
Optional: `limit` (1–1000, default 100); `step_id` and `journal` for `rewind`;
`value` (JSON) for `message`, where it is required (`value_required`); others are
refused with `option_not_allowed`. The first `limit` matching runs the operation
applies to, newest first, are fixed as targets when the command is first accepted,
and each is sent the ordinary single-run command with its current revision. The
reply is the bulk view, with `operation`, `selection` and `limit`; continuation,
receipts, withheld rows and conflicts work as in bulk controls. Policy action
`bulk_select`, then each item's own. See
[bulk actions on a search](../../docs/execution-primitives.md#bulk-actions-on-a-search).

`bulk_preview(client, query)` POSTs `operation`, `selection` and optional `limit` to
`/v1/bulk/preview` and acts on nothing. It returns `matched` and `by_status` (runs
the selection matches), `eligible` (those the operation applies to), `selected` (how
many a batch would take), `sample` (the first 20 of them: `workflow_id`, `name`,
`status`, `created_at_unix_ms`, `tags`) and `as_of_unix_ms`, with `list` and per-run
`read` authority.

## Recurring schedules

Schedules are immutable workflow/input templates referencing trusted registration.
Their execution uses the bounded native scheduler with fixed UTC intervals or
IANA-timezone cron expressions. Registered operations may execute locally or through
remote workers. The immutable overlap policy controls concurrent occurrences; see
[Scheduling](../../docs/scheduling.md) for DST and retained timezone rules.

| Method | POST route | Required body |
| --- | --- | --- |
| `create_schedule(client, command)` | `/v1/schedules` | `command_id`, `schedule_id`, `workflow`, `version`, `input`, `reason`, `start_at_unix_ms`, `timezone`, `misfire`, `misfire_grace_ms`, `enabled`, exactly one of `interval_ms` / `cron` / `once: true` |
| `set_schedule(client, id, command)` | `/v1/schedules/:id/set` | `command_id`, `expected_revision`, `enabled`, `reason` |
| `trigger_schedule(client, id, command)` | `/v1/schedules/:id/trigger` | `command_id`, `expected_revision`, `reason` |
| `backfill_schedule(client, id, command)` | `/v1/schedules/:id/backfill` | `command_id`, `expected_revision`, `start_at_unix_ms`, `end_before_unix_ms` (a past range, at most 1,000 slots), `reason`; see [backfill](../../docs/scheduling.md#backfill) |

`workflow`/`version` must be allowlisted for the principal and registered by the host;
the API accepts no executable definition. `input` is bounded JSON, preserving nulls.
`timezone` must be `"UTC"` for intervals and one-off runs, or a bundled IANA name for cron;
`once: true` submits the workflow once at `start_at_unix_ms`, then disables the schedule;
`enabled` is a boolean; `misfire` is `"skip"` or `"coalesce"`. `interval_ms` is
1000–31536000000; `cron` is a numeric five-field expression (≤256 bytes). `start_at_unix_ms` is a positive JSON-safe integer;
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

## Event triggers

| Client function | Route | Body |
| --- | --- | --- |
| `create_event_trigger(client, command)` | `POST /v1/event-triggers` | `command_id`, `trigger_id`, `event_type`, `workflow`, `version` (from the credential's registered workflows), `input`, `enabled`, `reason`, optional `filter` (≤8 conditions, each `path` and one [operator](../../docs/execution-primitives.md#conditions): `equals`, `not_equals`, `in`, `not_in`, `gt`, `gte`, `lt`, `lte`, `exists`, `contains`, `starts_with`) and `batch` (`{max_size` 1–100, `timeout_ms` 1,000–3,600,000, optional `key` path`}`) |
| `event_triggers(client)` / `event_trigger(client, id)` | `GET /v1/event-triggers[/:id]` | none |
| `set_event_trigger(client, id, command)` | `POST /v1/event-triggers/:id/set` | `command_id`, `expected_revision`, `enabled`, `reason` |
| `publish_event(client, event)` | `POST /v1/events` | `event_id`, `type`, JSON `payload` (≤64 KiB); returns `runs` with `trigger_id`, `status` (`accepted`/`rejected`, `reason`, or `batched` while the event waits in a batch; `batch_size`) and `workflow_id`, plus `resumed` (runs whose steps were waiting for this event) and `cancelled` (runs whose definition's `cancel_on` matched) |

`send_request(client, id, body)` posts `{request_id, step_id, name, value, timeout_ms}`
to `/v1/runs/:run/requests` and returns `{response}` once the step answers with a
journal `respond`. A step not waiting for `name` yet gets the request queued (in
order, up to 32 per step, else 409 `request_queue_full`) until its next wait for
`name`; a step or run that finishes first returns 409 `request_not_accepted`. A
passed timeout returns 504 `request_timeout` and the request stays delivered or
queued; retrying a `request_id` returns the same response. Native permissions are `request` and `signal`.

Native permissions are `manage_event_triggers`, `read_event_trigger`,
`list_event_triggers` and `publish_event`; runs also need the trigger owner's current
`submit` authority. Republishing an `event_id` returns the same runs. A batched trigger
starts one run per batch of events (see the [Elixir SDK](../loom_elixir/README.md#event-triggers)). `GET /v1/events`
remains the event-history feed.

`POST /v1/webhooks/:name` receives a signed third-party webhook for a source
configured with `webhooks:` and publishes it as an event; it reads no bearer
credential. See [inbound webhooks](../../docs/webhooks.md).

## Service roles and capability discovery

The trusted resolver may include `roles: [:application, :operator, :accounting,
:reporter]`, selecting only the roles that credential actually holds. Omission
defaults to `[:application]`; empty/unknown roles fail authentication. Roles are
never accepted in a body, header override or query. Native per-action policy is
still checked, including on exact replay and receipt reads.

| Role | Additional routes it permits |
| --- | --- |
| `application` | No extra sensitive routes; ordinary scoped routes rely on native policy |
| `operator` | Deployments, capacity, outstanding-capacity and instance telemetry |
| `accounting` | Instance budget settings and verified usage corrections |
| `reporter` | Host-reported attempt evidence |

Roles may be combined. An operator does not implicitly become an accountant or
evidence reporter. Role checks gate these routes; the host must also enforce native
permissions in optional projections and background work. For example, deny native
`observe_capacity` to application callers if list/aggregate execution summaries must
withhold shared ceilings. A role alone never verifies a provider receipt.

`capabilities(client)` calls `GET /v1/capabilities` without options. It returns
`schema_version: 1`, `api_version: "1"`, sorted `methods`, `features`,
`scope_mode: "credential"` and `authorization: "native_policy_required"`.
The method list reflects supported APIs filtered by service role, not a grant of
native authority or a promise that data/providers are available. Feature names are
`session_correlation`, `event_type_filters`, `sse_pages`, `activity_sse_pages`.
Scope delegation remains credential-based: the host issues/resolves a credential
for each authorized exact scope. A request cannot choose another tenant/resource.

## Instance administration

These settings are shared by **all scopes in an instance**, despite scoped command
receipts. They do not create account quotas, named pools or remote worker capacity.

| Client family | GET/POST route | POST fields | Native read/write permission |
| --- | --- | --- | --- |
| `capacity`, `set_capacity`, `capacity_result` | `/v1/admin/capacity` | `command_id`, `expected_revision`, `reason`, `max_workers` (0–1024) | `observe_capacity` / `manage_capacity` |
| `outstanding_capacity`, `set_outstanding_capacity`, `outstanding_capacity_result` | `/v1/admin/outstanding-capacity` | Same common fields, `max_outstanding` (0–1000000 or null) | `observe_capacity` / `manage_outstanding_capacity` |
| `budget`, `set_budget`, `budget_result` | `/v1/admin/budget` | Same common fields, `budget_microunits` (0–9007199254740991 or null) | `observe_budget` / `manage_budget` |

Reads take only `client`; writes take `(client, command)`. Each receipt method takes
`(client, command_id)` and GETs the family route plus `/commands/:command_id`.
GETs accept no query fields. Reasons are nonblank text up to 4096 bytes. Settings
and command receipts persist; a replay returns its original receipt without restoring
an older limit. Different actors/scopes cannot read one another's receipts.

Zero worker capacity pauses starts while active work drains. Outstanding capacity
limits admissions; null is unlimited. A lower ceiling does not cancel admitted work.
Budget is cumulative execution accounting: null disables new checks but preserves
charges and liabilities. Raising a limit neither retries failed work nor resets
spend. Product prices, entitlements and Stripe remain outside Loom.

### Definition pause

Unlike the instance settings above, a definition pause is **scoped**: it applies to
one definition `name` within the credential's scope. Both routes need the
`:operator` service role and native `observe_definition_pause` /
`manage_definition_pause`.

| Client function | Route | Body |
| --- | --- | --- |
| `definition_pause(client, name)` | `GET /v1/definitions/:name/pause` | none; returns `paused`, `revision`, `mode`, `max_held`, `max_hold_ms`, `release_per_second`, `held_count`, `oldest_held_at_unix_ms`, `reason`, `actor_id`, `changed_at_unix_ms` (revision 0 when never paused) |
| `set_definition_pause(client, name, command)` | `POST /v1/definitions/:name/pause` | `command_id`, `expected_revision`, boolean `paused`, nonblank `reason`; optional `mode` (`hold`/`reject`), `max_held` (1–10000), `max_hold_ms` (1000–604800000), `release_per_second` (1–1000) |

In the default `hold` mode, new submissions and scheduled occurrences of that name
are accepted as runs with status `held` in a bounded FIFO backlog; nothing starts. A
full backlog returns 409 `definition_hold_full`. After resume, held runs start in
arrival order at `release_per_second` through normal admission, and new submissions
join the backlog tail until it drains. A released run's deadline starts at release.
With `max_hold_ms`, older held runs are cancelled (`workflow_hold_expired`). Held
runs can be cancelled with the normal cancel route. In `reject` mode, submissions
return 409 `definition_paused`. Admitted runs and children of running parents
continue in both modes. Policy fields persist until changed; replay returns the
original receipt.

### Worker build

The current worker build is also **scoped** (see
[worker versioning](../../docs/worker-versioning.md)). The routes need the
`:operator` service role and native `observe_worker_build` / `manage_worker_build`.

| Client function | Route | Body |
| --- | --- | --- |
| `worker_build(client)` | `GET /v1/admin/worker-build` | none; returns `current` (null when unset), `ramp` (`build`, `percent`, `rollback`, `started_at_unix_ms`, `completed`, `failed`, or null), `rolled_back` (the last automatic rollback, or null), `revision`, `reason`, `actor_id`, `changed_at_unix_ms` |
| `set_worker_build(client, command)` | `POST /v1/admin/worker-build` | `command_id`, `expected_revision`, `current` (a build ID or null), nonblank `reason`, optional `ramp` (`{build, percent` 1–99`, rollback?: {min_runs` 1–10,000`, max_failure_percent` 1–100`}}` or null to end it; see [gradual rollout](../../docs/worker-versioning.md#rolling-out-a-build-gradually)); returns a receipt with `previous`, `current` and `ramp` |
| `worker_build_result(client, id)` | `GET /v1/admin/worker-build/commands/:id` | none; the creating actor's receipt |
| `recover_build(client, command)` | `POST /v1/admin/worker-build/recover` | `command_id`, `bad_build`, nonblank `reason`, optional `statuses` (default `["failed"]`), `workflow_ids` (at most 100), `journal` (`fresh` by default or `reuse`), `limit` (1–100, default 50); rewinds the finished runs the build touched (a child through its top run) onto the current build, each once, and returns the bulk view (`bulk_result`); send new commands until one returns no rows; `409 bad_build_is_current` while it is still current, `409 bad_build_is_ramping` while a ramp uses it, `409 current_build_required` while no build is current |

Runs submitted while a build is current are pinned to it (`worker_build` in their
summary, and `?worker_build=` filters `GET /v1/runs`). Workers send `build_id`
with `discover` and `claim`; a pinned run's attempts are offered to, and claimable
by, only workers of its build (otherwise 409 `placement_mismatch`). Unpinned runs,
and definitions with `versioning: auto_upgrade`, follow the current build.

### Deployments

On a server that takes them (`deployments: true`; the durable server and
`mix loom.serve` do, others answer 404), workflows are deployed while it runs. The
client functions are in `Loom.Client.Deployments`.

| Client call | Route | Body |
| --- | --- | --- |
| `list(client)` | `GET /v1/deployments` | none; `workflows`, `retired` (the last 1,000), `operations`, `revision`, and `folder`: `status` (`deployed` or `refused`), `problems`, `restart_needed` |
| `get(client, name, version)` | `GET /v1/deployments/:name/:version` | none; the version with its `definition`, also when retired |
| `deploy(client, command)` | `POST /v1/deployments` | `workflows` (up to 100 definitions), `operations` (settings by `name@version`, as in `operations.json`, without `http`), `dry_run`; up to 1 MiB |
| `retire(client, command)` | `POST /v1/deployments/retire` | `workflows` and `operations` as `[name, version]` pairs, `dry_run` |

`deploy` and `retire` need the `operator` role and native `manage_deployments`; reading
needs `observe_deployments`. They carry no `command_id`: the same deployment again
changes nothing. A deployment is all or nothing. Refused, it answers 409
`deployment_refused` with `problems`, every one of them:

| `problem` | Meaning |
| --- | --- |
| `invalid_definition` | The definition is not valid; `detail` says where |
| `version_changed` | This name and version was deployed with other content: use a new `definition_version` |
| `duplicate_version` | The request has the version twice |
| `operation_changed` | The operation was deployed with other `fields` that runs rely on: use a new operation version |
| `invalid_setting` | A setting of an operation is unknown or out of range; `message` names it |
| `http_needs_operations_json` | The server's own HTTP destinations are set in its files only |
| `configured_by_host` | The operation belongs to the host's configuration |
| `held_by_other_source` | Retire: the version is (also) in the server's folder; remove its file |
| `operation_in_use` | Retire: an active version names the operation |
| `not_deployed` | Retire: there is no such version or operation |
| `too_many_workflows`, `too_many_operations` | Over 1,000 active versions or operations |

A retired version answers 404 `unknown_workflow` to new runs. Its runs go on and failed
ones can be retried. Schedules and event triggers keep the definition they were created
with.

## Reported evidence, accounting corrections and visibility

`report_attempt(client, run, step, attempt, command)` POSTs to the attempt path plus
`/reports`. It requires reporter role and native `report_attempt`. Body fields are
`command_id`, `expected_revision` (the attempt report revision, initially 0),
nonblank `reason` (≤512 bytes), and optional `measurements`/`attribution`. Omission
retains the previous value; supplied fields replace absolute values.

```json
{"command_id":"final-report","expected_revision":0,"reason":"Final model counts",
 "measurements":{"status":"reported","counters":[
   {"name":"input_tokens","unit":"tokens","value":120}
 ]},
 "attribution":{"status":"reported","identities":[
   {"kind":"model","name":"fixture-model","source":"gateway"}
 ]}}
```

Measurement status is `reported`, `not_applicable` or `unknown`; `reported` requires
1–16 counters and the other statuses require an empty array. Metric names must be
unique. Names/units and identity kinds match `[a-z0-9._-]+`, length 1–64 bytes.
Counters are nonnegative JSON-safe integers. Attribution uses the same status
names and requires 1–8 distinct identities for `reported`, otherwise none; `name`
must be nonblank and, like optional `source`, is ≤160 bytes. At least one of
measurements/attribution must be supplied; the encoded native report is bounded
at 8192 bytes. Nested wire
objects omit `schema_version`; the server inserts it. Reports never settle charges
or execution outcomes. Up to 32 report revisions are retained. Replay returns the
same revision with `duplicate: true`; a changed command returns `command_conflict`.

`measurements(client, run, metrics, options)` GETs `/v1/runs/:run/measurements`.
`metrics` is 1–16 `{name, unit}` objects, encoded as one JSON query value. Options:
`attempt_scan_limit` (1–10000), `include_contributors` (boolean),
`contributor_cursor` (≤1024 bytes), `contributor_limit` (1–100). Current native read
permission applies. Missing/conflicting observations preserve unknown totals;
contributor pages preserve snapshot-change semantics. Child usage is not summed.

`correct_usage(client, run, step, attempt, command)` POSTs to the attempt path plus
`/usage-corrections`. Accounting role and native `correct_usage` are required. Body:
`command_id`, `expected_revision` (reviewed workflow revision),
`expected_usage_microunits`, replacement `usage_microunits` (both nonnegative
JSON-safe integers), `receipt_ref` (nonempty ≤256 bytes), `reason` (≤512 bytes).
The host must verify the correction receipt against the original effect and command.
This corrects already verified usage; it does not infer usage from token reports.
Attempt evidence retains the original charge and correction history while withholding
private receipt references and correction reasons.

`executors`, `resources` and `telemetry` take only `client` and GET their names
under `/v1/`. No query fields are accepted. Inventory/resource routes preserve native
scope, per-row visibility, freshness, unavailable/not-configured statuses and bounds.
They do not register workers or grant execution authority. Telemetry requires operator
role plus `observe_telemetry`; it observes opt-in instance counters, resets at restart,
and is not a durable billing ledger. Native `observe_executors`/`observe_executor`
and `observe_resources`/per-resource checks remain authoritative.

## Child submission

`submit_child(client, run, step, attempt, command)` POSTs to the parent attempt's
`/child-runs` route. Use the normal submission body, optionally adding `span_id`
for a retained parent span. Caller-supplied `parent_run`, scope and context fields
are rejected. The parent must be an authorized active attempt in the same exact
scope; link and child creation commit atomically. At most 64 children are retained
per attempt. Exact replay recovers the original child even after the parent finishes.
New submissions against a finished parent fail. Children are independent workflows:
this adds no automatic join, cancellation propagation or shared budget aggregation.

## Acknowledged SSE consumers

`subscribe(client, run, options)` and
`subscribe_activity(client, run, step, attempt, options)` start linked temporary
client processes. They use the existing event/activity read routes with
`Accept: text/event-stream`. No server-side subscription record is created.
Startup validates options; HTTP authentication/read failures arrive asynchronously.

Event SSE pages retain per-event `id`, `event` and JSON `data`, then include one
`event: loom_page` frame containing page metadata without `events`. Activity sends
one `event: loom_activity_page` frame with the complete activity projection.
Connections close after a page. Reserved metadata frames carry no event ID.
The client requires complete metadata and ordered sequence IDs; truncated or malformed
pages fail without advancing the acknowledged cursor. Page bodies are capped at 1 MiB
while streaming successful responses; OTP handles non-success response buffering.

Consumers send `{:loom_events, pid, events, cursor}` or
`{:loom_activity, pid, page}`. Process/deduplicate and durably store the cursor,
then call `Loom.Client.Subscription.ack(pid, cursor)` **from the subscriber process**.
Only one page may be outstanding; there is no fetching while awaiting acknowledgement.
Activity delivers the initial empty page as well, so capture metadata is observable.
Use `Loom.Client.Subscription.stop(pid)` to cancel the consumer and in-flight read;
subscriber death also stops it. Neither action cancels a workflow.

Options: `subscriber` (default caller), `after_sequence` (default 0), `limit`
(events 1–100/default 100; activity 1–64/default 64), `interval` (10–60000 ms/default
250). Events also accept `types`. Transient GET failures (transport, 429, 502, 503,
504) reconnect with capped exponential delay: `retry_min` (10–60000 ms/default 250),
`retry_max` (at least minimum, at most 60000/default 30000), `max_retries` (0–16/default
8). Each retry sends `{:loom_subscription_retry, pid, details}`. Successful pages
reset the consecutive failure count. Commands are never automatically retried.

Final errors send `{:loom_subscription_error, pid, error}` and stop normally.
Expired/ahead event cursors retain HTTP error bounds. Activity gaps/ahead cursors
stop with `reason: :cursor_recovery_required` and the observed page. Read a fresh
snapshot or retained bounds and deliberately start a new consumer; no automatic
gap skipping occurs. Only processed cursors belong in durable application storage;
the consumer's cursor is volatile. Reconnects can redeliver data, and previously
delivered data cannot be retracted after permission revocation.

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
| 409 | `idempotency_conflict`, `command_conflict`, `stale_revision`, `stale_cursor`, `cursor_expired`, `cursor_ahead` |
| 413 / 415 | Oversized POST body / unsupported POST media type |
| 422 | `invalid_request`, `invalid_input`, `invalid_cursor`, `query_limit_exceeded`, other rejected native requests |
| 503 | Instance unavailable or restarting |

For cursor recovery, read the current snapshot and deliberately restart the
applicable query. Do not silently skip retained-history gaps. An HTTP timeout on a
command leaves its outcome unknown; replay the identical command and scope.

## Remote worker protocol

Worker credentials have exactly `roles: [:worker]`; combining that role with
application/operator roles is rejected. They can access capabilities and the seven
worker routes only. Application/operator credentials cannot call worker routes.
Native `worker_discover`, `worker_pending`, `worker_claim`, `worker_start`, `worker_heartbeat`,
`worker_complete` and `worker_status` actions remain mandatory, including replay.
Claim/start/renew also require the original submitting context's current execute,
retry and repair grants.

All routes below use `POST /v1/worker/<action>`. Unlike workflow administration,
these requests bind the original attempt and claim rather than a changing workflow
revision. Worker identity comes from the authenticated actor, never a body field.

| Action | Required JSON fields | Result |
| --- | --- | --- |
| `discover` | `operations`: 1–32 `{operation, version}` objects; optional `after_id`, `limit` (1–64), `wait_ms` (0–25,000) | Scoped live candidates across workflows, `after_id` and `scan_complete` |
| `pending` | `workflow_id` | Unclaimed live attempts for this known workflow |
| `claim` | `workflow_id`, `attempt_id`, `claim_id` | Frozen envelope and lease deadline; exact replay returns original receipt |
| `start` | Same identity | Permission to start until returned lease deadline; replay does not extend it |
| `heartbeat` | Same identity, positive `sequence` | Lease deadline, `server_time_unix_ms` and `cancel_requested`; duplicate sequence returns original reply |
| `complete` | Same identity, `outcome`, `output`, `receipt_ref`; optional `usage_microunits`, boolean `retryable`, `retry_after_ms` (0–86400000) | Durable evidence receipt; `requires_reconciliation` is true if already interrupted |
| `status` | Same identity | Current mailbox state, lease deadline, cancellation flag and completion presence |

Outcomes are `completed`, `failed`, `cancelled`, `uncertain`, and `yielded` for a
journaled operation that recorded a sleep or wait (`journal_begin` returned `yield`);
the step then waits and a later attempt resumes it. The service constructs
the result's correlation fields from its frozen intent; clients cannot override
operation identity, generation, digest, scope or deadline. Receipt assertions still
need the application's completion/reconciliation policy before settling an effect
or accounting. The usual 128 KiB request limit and native output limit both apply.
JSON nulls are preserved. Unknown fields and invalid enums are rejected without
creating atoms. `claim_conflict`, `lease_expired`, `stale_sequence` and conflicting
completion replay return 409. So does completing before start (`attempt_not_started`).

Leases last 30 seconds unless the instance or the operation sets `lease_ms` (3 s to 10 min;
claims and heartbeats report it), and never extend the original operation deadline.
A lost response means replay the exact claim, start, heartbeat sequence or completion;
never create another effect. Check the returned deadline even on replay. A completion
receipt says the evidence was recorded, not that a graph advanced. A later restart,
cancellation or lease expiry can require reconciliation despite an earlier live
receipt. New heartbeat sequences report current cancellation; old sequence replay is
an immutable receipt and must not be treated as a fresh cancellation observation.

A `failed` completion on a step that declares an automatic `retry` policy schedules a
new attempt after the step's backoff delay, or after `retry_after_ms` if that is longer.
Eligible operations are read-only, idempotent, or billable with host-registered
`automatic_retry`; a billable failure also needs verified `usage_microunits`;
that attempt appears in `pending` with a new `attempt_id` and the next `generation`.
Send `"retryable": false` to make the failure final. The replaced attempt's `retry`
projection reports `"status": "automatic_retry"` with `next_attempt`, `max_attempts`,
`delay_ms` and `not_before_unix_ms`, and the run's events include
`operation_retry_scheduled`. Uncertain, expired or cancelled work never retries
automatically.

When a lease expires, a journaled step gets a new attempt, as long as every call it left
open is safe to repeat. A completion that arrives after the expiry does not change that:
the new attempt reuses the recorded calls. Any other step is not reassigned: expiry
suspends the run, and a late completion remains available to `reconcile`, then `resume`
when eligible.

While its lease holds, a worker should keep repeating a request that got no answer, or
502, 503 or 504: Loom may be restarting. The SDKs do. `cancel_effect` records cancellation intent; only a verified
worker result establishes cleanup. Live completion advances dependencies.

### Discoverable workers and reattachment

Discovery scans at most `limit` candidate attempts, default 32, within the exact
credential scope. Operation/version filters and native `worker_pending` checks may
produce an empty page with more candidates remaining. Continue from `after_id`
until `scan_complete`, then restart from the empty cursor to observe new work.
Discovery is observational; claim/start/renewal independently check authority.
Self-advertised operation filters grant no execution permission.

Configure the instance with `remote: %{max_outstanding: 64, recovery: :reattach,
cancel_grace_ms: 8000}` as needed. The remote ceiling is 1–1024 (default 64),
independent of local execution slots. Held uncertain attempts count toward it;
existing overall outstanding and budget limits still apply. Saturation follows
normal admission denial/hold behavior, without a fairness guarantee.

`lease_ms` (3,000–600,000, default 30,000) is how long a claim or heartbeat holds an
attempt. A worker that stops renewing for that long is lost, and its step
recovers. An operation registration can set its own `lease_ms` (remote operations
only). Use a few seconds for interactive agents, so a dead worker is replaced
quickly, and longer for workers that pause, such as under heavy garbage collection
or on flaky networks. Claim and heartbeat replies carry the granted `lease_ms`; the
SDKs and push dispatchers renew at least three times per lease.

Recovery defaults to `:explicit`. Opt-in `:reattach` must be recorded at workflow
submission and still enabled at restart. Only compatible remote-only workflows
(with optional gates), current native `reattach` authority, an unexpired workflow,
and valid live attempts or timely recorded results qualify. Reattachment restores
watchers for the same attempt identities and reservations. Ineligible workflows
retain conservative suspension and explicit recovery.

Cancellation grace is 0–30000 milliseconds, default zero. It allows verified cleanup
to settle while cancelling and never extends the original lease. No observed result
means uncertainty. Independent worker supervision and receipt recovery are available
in [`Loom.Client.Worker.Runtime`](../loom_client/README.md#supervised-runtime).
The current host requires schema 21. Worker presence, named pools, resource fences
and tracing are implemented; the [original fleet design](../../docs/archive/design/worker-fleet-plan.md)
records the initial recovery rationale.


`journal_begin` with `kind: "continue"` and `input` starts a run of the same
definition (continue-as-new); the reply's `result.workflow_id` is the successor, and
the worker then completes the attempt with `{"continued_as": id}`. Run projections
report `continued_from`.

A journaled step waits for an event with `journal_begin` `kind: "event"`,
`event_type`, `timeout_ms` and an optional `filter` (≤8 conditions, each `path` and one [operator](../../docs/execution-primitives.md#conditions));
the reply is `yield`, and the resumed attempt's begin returns the event as `result`
or `wait_outcome: "timed_out"`.

`journal_begin` with `kind: "rate_limit"`, `limiter`, optional `limit_key`, `units`
(default 1) and `wait_ms` (0–60,000) takes units from a [shared rate
limiter](../../docs/execution-primitives.md#shared-rate-limits). The reply is
`completed` with `result: {units, remaining}` (later attempts get the same grant),
`retry` with `retry_after_ms` when the units will be there within `wait_ms`
(nothing is recorded; ask again after that long), or `yield`, after which the step
resumes and asks again once they will have refilled. `kind: "rate_limit_settle"`
with `acquired_key` and the `units` actually used refunds or charges the difference
once and replies `result: {delta}`. Errors are `rate_limiter_not_configured`,
`rate_limit_units_exceed_limit`, `rate_limit_not_acquired` and
`rate_limit_already_settled`.

A call's `journal_begin` may carry `cache: {ttl_ms, name?}` (1,000–2,592,000,000 ms;
`read_only` and `billable` calls only). If a run in the same scope recorded a
result for the same input within the TTL, the reply is `completed` with that
`result` and `cached: true`, and nothing runs; otherwise `new`, and a completed
commit stores the result. `POST /v1/step-cache/clear` with `namespace` empties one
cache namespace of the caller's scope (`manage_step_cache`) and returns `cleared`.
See [cross-run cache](../../docs/execution-primitives.md#cross-run-cache).

`journal_begin` kind `wait_any` with `branches` (1–8 objects: `name` and one of
`signal` with optional `schema`, `message: true`, or `event` with optional `filter`)
and `timeout_ms` waits for the first of them; a branch may also be `child` (the spawn
key of a child run this step started, which wins with its `status`, `workflow_id`
and `output` when it finishes). The reply is `yield` (the step waits
as `waiting_signal`), or `completed` with `result` `{name, value}` when a queued
message wins at once or on a later attempt; a timeout records
`{name: "timeout", value: null}` with `wait_outcome: "timed_out"`. Signals, messages
and events reach it as they reach single waits. Malformed branches are 422
`invalid_wait_branches`. See
[waiting for the first of several things](../../docs/execution-primitives.md#waiting-for-the-first-of-several-things).

`journal_begin` kinds `memory_get`, `memory_list`, `memory_put` and `memory_delete`
read, list, write or delete keys of a durable memory store in the run's scope:
`store`, `memory_key`, and for a put `value` (JSON, at most 64 KiB) with optional
`expected_revision` (0: the key must not exist) and `ttl_ms` (1,000 to
315,360,000,000); a list takes `prefix`, `after` and `limit` (1–100, default 20), and an entry whose value
is too large for a 64 KiB page has `value: null` and `value_omitted: true`.
The reply is `completed` with `result` `{value, revision}` (revision 0: absent),
`{entries, next}`, `{written, revision}` or `{deleted, revision}`; a failed
`expected_revision` gives `written`/`deleted` false and the current revision.
Asked again, the recorded result comes back and nothing is written twice. Hosts
use `GET /v1/memory/{store}/{key}` and `GET /v1/memory/{store}` (`prefix`, `after`,
`limit` up to 100) with `read_memory`, and `POST /v1/memory/{store}/{key}` with
`value` and optional `expected_revision` and `ttl_ms`, and
`POST /v1/memory/{store}/{key}/delete` (`write_memory`); a mismatch there is 409
`stale_revision`, a full store 409 `memory_store_full`, and an oversized value 422
`memory_value_too_large`. An expired key reads as absent. See
[durable memory](../../docs/execution-primitives.md#durable-memory).

### Push attempt tokens

A server with [push endpoints](README.md#push-endpoints) sends each invocation an
attempt token (`loom-push.` prefix) for the function's calls back to these routes.
It authenticates as the endpoint's worker context, but only for `journal_begin`,
`journal_commit`, `stream_emit`, `status` and `complete`, only with that attempt's
`workflow_id`, `attempt_id` and `claim_id`, and never with `scope`; anything else
returns 403. It expires shortly after the invocation deadline. Host credential
resolvers never see these tokens.

### Multi-scope worker credentials

A worker principal may carry `scopes`: 1–64 further exact scopes
(`application`, `tenant`, `resource`) besides its context scope, so one executor fleet
can serve several tenants with one revocable credential. Only worker principals may
carry `scopes`; duplicates, empty lists and partial scopes make the principal invalid.

- Every worker request may add `"scope": {"application", "tenant", "resource"}`. It
  must be one of the credential's granted scopes, otherwise the call is refused with
  `forbidden`; without it, the credential's context scope is used. The actor never
  changes: identity still comes only from the credential.
- The selected scope becomes the native context for that call, so native policy
  authorizes each call in that scope, and a workflow from another scope is simply not
  found there.
- `discover` without `scope` walks every granted scope in order and labels each
  candidate with its `scope`. Cursors are per scope: a multi-scope `discover` with
  `after_id` must name its `scope`. Carry the candidate's `scope` into `claim`,
  `start`, `heartbeat`, `complete` and `status` for that attempt.
- Single-scope credentials behave as before, and their candidates carry no `scope`.
- A multi-scope `discover` with `wait_ms` waits once, across all granted scopes.

### Waiting discovery

`discover` with `wait_ms` is a long poll: when the first page (no `after_id`) has
nothing to claim, the request waits until an attempt for the caller's scope is
queued, and answers the moment it is, or returns an empty page when `wait_ms`
passes. The engine wakes waiting requests when it queues a remote attempt (also
across connected nodes), and each waiter rechecks storage every second, so a missed
wake-up only costs latency. An idle worker therefore makes one request per wait
instead of one per poll interval, and a new attempt is handed over in milliseconds.
The JavaScript, Python and Go workers wait 5 s per idle request by default and fall
back to polling on a server that rejects `wait_ms`.

## Execution primitives and observations

`Loom.Client.Worker` provides worker commands and application-facing `inventory`;
`Loom.Client.Leases` provides resource-fence methods and `Loom.Client.Pools` provides
named-pool controls. [Execution primitives](../../docs/execution-primitives.md)
specifies command fields, authority, replay, bounds and recovery semantics.

| Route | Contract | Native authority |
| --- | --- | --- |
| POST `/v1/runs/{id}/signals` | Revision-bound named signal; a value its wait's schema does not accept is refused (`signal_schema_mismatch`, [schemas](../../docs/execution-primitives.md#signal-and-message-schemas)). Optional `wait_ms` (0–60000) holds one that comes before its step waits until it does, and `wait_key` names a journaled wait. Refusals carry `run_status`, `revision` and `step_status`; `wait_closed` (409) means the wait is over ([named signals](../../docs/execution-primitives.md#named-signals)) | `signal` |
| POST `/v1/worker/presence` | Session, sequence, operations and occupancy | `worker_presence` |
| POST `/v1/worker/journal_begin` | Claimed identity, `key`, and either `effect` with optional JSON `input` (a call) or `kind` `sleep` with `duration_ms` / `wait` with `signal_name` and `timeout_ms` /
`spawn` with `child` (a name declared in the step's `spawn`) and optional `input` /
`join` with `keys` (1–64 spawn keys) / `respond` with the answered wait's `key` and
the response as `input`; returns `state` `new`, `completed` or `failed` (with `result`, and `wait_outcome` for waits), or `yield` | `worker_journal` |
| POST `/v1/worker/journal_commit` | Claimed identity, `key`, `outcome` (`completed`/`failed`, or `retry` with the error as `result` and optional `retry_after_ms` (0–86400000, the least the provider asked to wait) for a call begun with a `retry` policy: waits that or the policy's backoff, whichever is longer, and replies `retry` with `retry_after_ms`, `yield`, or `failed` with `retries_exhausted`; see [per-call retries](../../docs/execution-primitives.md#per-call-retries)), optional `result`, `receipt_ref`. A recorded outcome replies with its `state` and the `result` as recorded, which is what a later `journal_begin` returns: SDKs give the code that value, not the one sent | `worker_journal` |
| GET `/v1/runs/{id}/steps/{step}/journal` | One step's journal entries (application credentials) | `read` |
| GET `/v1/runs/{id}/steps/{step}/replay` | The step's recorded attempt envelope and `step_status`, for [replay checking](../../docs/worker-versioning.md#checking-a-change-against-recorded-runs) | `read` |
| POST `/v1/runs/{id}/steps/{step}/replay-check` | `requested` (keys asked so far) and `request` (a journal begin without identity): the recorded answer, or `state` `stop` with `reason` `frontier` or `diverged` (`divergence`: `key`, `reason`, `recorded`); or `done: true`: `status` and `divergences` (`not_requested`). Writes nothing | `read` |
| POST `/v1/worker/stream_emit` | Claimed, started identity, `channel` (1–64 bytes), optional JSON `data` (≤16 KiB); returns the entry's `sequence` | `worker_stream` |
| GET `/v1/runs/{id}/stream` | Entries after `after` (default 0), `limit` 1–500, optional `wait_ms` 0–25000 long poll; returns `entries`, `next_after`, `workflow_status`, `complete`. With `Accept: text/event-stream`, one SSE page: each entry's `id` is its sequence and `event` its channel, then an `event: loom_stream_page` frame | `read` |
| GET `/v1/workers` | Exact-scope ephemeral inventory | `observe_workers`, per-row `observe_worker` |
| POST `/v1/rate-limits` | Operator credentials: add or change one limiter (`command_id`, `expected_revision`, `limiter`, `reason`, `limit`, `period_ms`, optional `partition`, `max_keys`) or remove it (`remove: true`); returns a receipt with `previous`, `current` and `revision` | `manage_rate_limits` |
| GET `/v1/rate-limits/commands/:id` | Operator credentials: the creating actor's receipt | `observe_rate_limits` |
| POST `/v1/circuit-breakers` | Operator credentials: force one breaker open or closed, or back to auto (`command_id`, `circuit_breaker`, `state`: `open`, `closed` or `auto`, `reason`); returns a receipt with `previous` and `current` | `manage_circuit_breakers` |
| GET `/v1/circuit-breakers/commands/:id` | Operator credentials: the creating actor's receipt | `observe_circuit_breakers` |
| GET `/v1/circuit-breakers` | Circuit breakers: `name`, effective `state` (`closed`, `open`, `half_open`), `automatic_state`, `override`, `recent_failures`, `probes_in_flight`, `opened_count`, `config`, and while not closed `opened_at_unix_ms` and `retry_at_unix_ms`. Application and operator credentials | `observe_circuit_breakers` |
| GET `/v1/rate-limits` | Shared rate limiters (with the instance-wide `revision`): `name`, `limit`, `period_ms`, `partition`, `max_keys`, `active_keys` and up to 100 busiest `buckets` (`key`, `available`, `full_in_ms`; tenant-partitioned ones for the caller's scope only). Application and operator credentials | `observe_rate_limits` |
| POST `/v1/worker/reserve_usage` | Stable-call cost/token reservation; optional `rate_limits` (1–8 of `limiter`, `units`, `limit_key`, `settle: "tokens"`) take shared rate limit units with it, or return 429 `rate_limited` with `retry_after_ms`; the first capture settles `tokens` limits by the reported tokens | `reserve_usage` and execution permissions |
| POST `/v1/worker/capture_usage` | Immutable provider receipt capture | `capture_usage` |
| POST `/v1/worker/usage_status` | Original attempt's call receipt | `usage_status` |
| POST `/v1/leases/get` | Scoped resource's fence/state | `lease_read` |
| POST `/v1/leases/prepare` | Expected fence, holder and TTL | `lease_prepare` |
| POST `/v1/leases/activate` | Expected fence and receiver receipt | `lease_activate` |
| POST `/v1/leases/release` | Expected fence and revocation receipt | `lease_release` |

Presence and usage command routes require worker credentials. Inventory and leases
use application/operator principals plus native policy; workers cannot access them.
Loop/wait/child definitions remain host-deployed, not uploaded executable workflows.
Worker completion additionally accepts verifier `progress` evidence. Optional
`traceparent` correlation has no effect on command identity or effect authority.

## Runtime admission

`runtime_status` checks the originating application’s current execution permissions,
as well as worker authority and claim ownership. Revoked execution permission
returns 403; a cached lease cannot authorize another external effect. Workers
can still inspect their attempt with `status` and report `runtime_stopped`
under their own current permissions, so revocation does not prevent cleanup.

- Operator: `POST /v1/pools/get`, `POST /v1/pools/configure` via `Loom.Client.Pools`.
  Native `observe_pool`/`manage_pool` permissions remain mandatory.
- Worker: `POST /v1/worker/runtime_prepare`, `runtime_bound`, `runtime_status`,
  `runtime_stopped`. These bind a unique session ID to one immutable claim and
  retain capacity until authorized observed-stop evidence is recorded.
- `claim` returns 429 `pool_waiting` when named-pool admission must wait. Retry the
  same claim ID; this does not fail the workflow or start execution.
- `create_schedule` accepts optional `overlap: "allow" | "forbid" | "buffer_one" |
  "cancel_other"`. Existing callers retain `allow`. Manual overlap is 409
  `schedule_overlap`; automatic overlap records a skipped occurrence under `forbid`
  and a `buffered` one, started when the previous run finishes, under the others
  (see [overlap](../../docs/scheduling.md#overlap)). The policy is immutable in
  that schedule template.

See [runtime admission](../../docs/runtime-admission.md)
for exact bounds, grants, stop-proof requirements and the Airlock accounting bridge.

## Storage lifecycle

All lifecycle actions use `POST /v1/lifecycle/<action>` and the strict command
schemas in [OpenAPI](priv/openapi.json). Native SDK methods are
`Loom.Lifecycle.<action>(instance, context, command)`; independent client methods are
`Loom.Client.Lifecycle.<action>(client, command)`. Even reads take a JSON object body.
See [storage lifecycle](../../docs/storage-lifecycle.md) for all action fields,
roles, examples, bounds and the controlled restore procedure. Server credentials
resolve scope and actor; clients cannot supply either in the body.

## Workflow authoring

- `GET /v1/authoring/schema`: `workflow-v1` capabilities and the native-derived structural definition schema,
  including loops, waits and children. Existing `fixed-v1` definitions remain supported.
- `GET /v1/authoring/catalogue?limit=20&cursor=...`: at most 20 currently visible operation/workflow summaries. Native `observe_authoring`, per-operation `observe_operation`, and per-workflow `observe_workflow_definition` checks apply; workflows are also restricted by the credential allowlist. Follow `next_cursor` while `has_more`; refresh after `stale_cursor`.
- `POST /v1/authoring/validate` with `{ "definition": {...} }`: native structural/semantic validation plus available step-input contracts. Returns `valid`, `diagnostics`, `truncated`, `checks` and, for a structurally valid definition, `definition_digest`. Invalid authored source is a successful validation response with `valid: false`; authentication/request failures retain normal HTTP errors. This read-only POST needs no command ID.

Worker credentials cannot use these routes. Schema is generic public contract data;
catalogue and validation require current host permissions. Validation does not grant
execution authority. Unknown and invisible operations are both `operation_unavailable`.
Diagnostic paths use JSON Pointer with zero-based indices; at most 32 are returned.
`operation_contracts` is optional trusted server configuration keyed by
`{operation, version}`. Its bounded JSON-keyed description/input_schema/output_schema
metadata is separate from private operation options. Effects/dispatch/reservations
always come from the actual engine registry. See [Authoring](../../docs/authoring.md).

Submission and child submission optionally accept `expected_definition_digest`.
The service compares it to the exact registered definition before native admission;
a mismatch returns HTTP 409 `definition_version_conflict`. This prevents a registry
restart/change between CLI discovery and submission from silently selecting different
source. The existing native command still owns idempotency and frozen run definitions.
