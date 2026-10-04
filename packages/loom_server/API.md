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
- GET options are flat URL-encoded parameters. Booleans are exactly `true`/`false`,
  integers are unsigned decimal JSON-safe values, and enum names use the spellings
  below. Unknown/duplicate names, malformed percent encoding and array-style names
  are rejected. The query decoder accepts at most 8192 bytes; the HTTP server may
  impose a smaller total request-target limit before routing.
- POST schemas reject unknown/missing top-level fields. Client commands use stable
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
| `events(client, run, options)` | `/v1/runs/:run/events` | `Loom.events/4` (sequence/limit subset) |
| `attempts(client, run, options)` | `/v1/runs/:run/attempts` | `Loom.attempts/4` |
| `attempt(client, run, step, attempt)` | `/v1/runs/:run/steps/:step/attempts/:attempt` | `Loom.attempt/5` |
| `activity(client, run, step, attempt, options)` | `/v1/runs/:run/steps/:step/attempts/:attempt/activity` | `Loom.activity/6` |
| `spans(client, run, step, attempt, options)` | `/v1/runs/:run/steps/:step/attempts/:attempt/spans` | `Loom.spans/6` |
| `child_runs(client, run, step, attempt, options)` | `/v1/runs/:run/steps/:step/attempts/:attempt/child-runs` | `Loom.child_runs/6` |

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
