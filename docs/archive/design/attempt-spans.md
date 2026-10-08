# Explicit attempt spans — UX-05 first slice

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

2026-09-27. This contract supports instrumented model/tool observations for one exact
attempt. [Qualified CLI mappings](provider-spans.md) now cover Codex/Claude tools,
optional Claude model messages and OpenCode tool snapshots. [Child-run relationships](child-runs.md)
use a separate immutable submission contract; other producer formats are unreported. No existing logs are reconstructed
and no provider calls are needed.

## Producer audit

| Path | Existing evidence | Span readiness |
| --- | --- | --- |
| Native operation activity | Owner-bound synchronous callback, host redaction, exact attempt identity | Suitable transport for explicit reports |
| Loom Code CLI adapters | Explicit item/tool IDs and qualified lifecycle boundaries | Selected mappings in [provider spans](provider-spans.md); arbitrary event labels remain insufficient |
| Provider model attribution | Invocation-level reported identities, sometimes including subagents | Not individual call timing; unchanged |
| Dashboard synthetic operation | Host owns both boundaries and explicit nested calls | First instrumented producer and offline qualification fixture |
| Remote completion/reporting | Outcome and accounting evidence | No span ingestion outside the executing worker in this slice |

## Report and lifecycle

`Loom.Span.start(options, :model | :tool, name, parent: handle)` creates a random
128-bit ID and reports its start. `finish(options, handle, outcome)` reports the
same identity, parent, label and start with a terminal outcome/end. Instrumented
producers can send a full JSON snapshot through `Loom.Span.report/2` instead.
The reserved `metadata.loom_span` object contains exactly:

- `schema_version: 1`, `span_id` (UTF-8, 1–128 bytes), `parent_span_id` (ID or null).
- `kind: model | tool`, `name` (UTF-8, 1–160 bytes).
- `clock: producer_unix_ms | adapter_observed_unix_ms`, `started_at_unix_ms` and `finished_at_unix_ms`.
- `status: running | completed | failed | cancelled`.

Running requires a null finish; terminal outcomes require an integer finish.
Unix millisecond integers are bounded to the JSON-safe nonnegative range.
Reversed clock values remain evidence but yield no duration or plotted interval.
A missing finish remains unknown after the attempt ends; browser time never fills it.
Engine receipt time is separate from producer time. Adapter-observed clocks measure
receipt of CLI lifecycle events, including stream buffering and delivery; they are
not provider execution measurements. These are reported observations,
not authoritative operation outcomes, utilization, financial usage or call-count totals.

Identity, kind, name, start and parent are immutable. Only running→terminal or an
identical replay is accepted; conflicts reject the append. A new report may be a
complete terminal snapshot, but it must explicitly contain both endpoints.
Parents must already be retained in the same attempt. This ensures an acyclic tree;
maximum depth is eight below a root. Cross-attempt/run parents are unsupported.
Parentage never comes from timestamps, log proximity or provider event categories.

Reports use the existing activity owner-process restriction, active-attempt check,
`activity_append` authorization and configured host redactor. Only redacted reports
are materialized. Invalid snapshots are rejected. A withheld or stripped snapshot
returns `span_withheld` from the SDK helper. Hosts must explicitly sanitize labels;
no prompt, arguments, response or exception text is automatically included.

## Retention, reads and compatibility

Up to 64 accepted spans per attempt are materialized in its existing activity
storage record. They survive rolling-log eviction and expire with the retained
attempt. Existing measurement/report keys are preserved. No database schema
migration is required. The first 64 identities are retained; extra identities
are rejected, while existing running spans can still close. Each report consumes
one of activity's 1024 capture records; exhausted activity can leave a missing end.
There is no background queue, history scan or cross-attempt query.

`Loom.spans(instance, context, workflow, step, attempt, options)` wraps native
`loom_query:spans/3`. Every read rechecks current scope, read authority and exact
attempt ownership within a coherent read transaction. `limit` is 1–64 and
`after_sequence` is a nonnegative insertion ordinal; default is the full retained
set. Parents precede children. Closing spans preserves ordinals. To observe updated
ends, read again from zero; paging is not a frozen export. The caller supplies all
identity bindings and the integer cursor grants no authority. An ahead cursor is
explicit. Total/limit/capture flags and `coverage: instrumented_only` accompany reads.
Empty legacy results mean no spans reported, not that no calls occurred.

## Dashboard

Only Execution → Timeline with an explicitly selected attempt loads spans: one
bounded span read and one bounded child-run page, never one query per timeline row. That attempt's spans
appear below it, nested by explicit parent ID. The existing engine axis is retained;
producer timestamps outside it remain unplotted with a visible explanation. They
are not clipped or used to stretch unrelated engine timing. Missing endpoints show
only known in-range boundaries. Model/tool colors and labels identify reported timing.

`span` bookmarks include exact step and attempt identity. Selection is immediate,
with one highlighted row; the inspector exposes reported outcome, raw boundaries,
clock and parent identity. Selecting another attempt/step/wait clears the span.
Graph/Timeline and tab switches preserve explicit evidence selection. Span data
is cleared on target change or authority loss. The original graph remains default.

The manually launched synthetic sample includes overlapping tool observations,
a failed tool and a deliberately missing model finish. All labels declare synthetic
work; existing persisted runs are never backfilled. The [CLI extension](provider-spans.md)
supplies selected provider-specific spans. Child-run linkage, cross-attempt tracing
and complete-call coverage remain unavailable. Those remain on the UX-05 backlog.
