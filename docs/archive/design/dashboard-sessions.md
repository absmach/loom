# UX-08 — Sessions and related runs

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: complete and qualified.

A session groups host-declared conversations or requests. It does not create an
execution scope, scheduler, Airlock sandbox session, shared approval, or billing
account. Existing graph/timeline, step inspector and run-history placement stay intact.

## Trusted identity and durable membership

A submission may include `session: %{namespace: ..., id: ...}`. Both fields are
bounded native IDs. Identity is the tuple **instance + application + tenant + resource
+ namespace + ID**. The host derives it from its trusted conversation/request record.
It must not accept arbitrary model output or copy unauthenticated request fields.

The existing `submit` authorization still applies. Session-bearing submissions
also require `correlate_session` authorization of the full command, including on
replay. The host can validate ownership and namespace against its source record.
Membership is immutable and part of submission idempotency; changing it on replay
is a conflict. Unrelated legacy runs remain ungrouped. Child and scheduled runs do
not inherit membership; hosts explicitly attach the same identity when appropriate.

Membership is stored in the existing durable submission. Session-bearing compact
collection projections use the existing native tagged format; positional p1/p2 rows
remain byte-compatible. No SQL schema change or backfill is required. Public run
summaries expose the session or `null` when none was declared.

## Authorized, bounded investigation

`Loom.sessions/3` / `loom_query:sessions/3` lists distinct sessions across all run
dates in the current scope. A `session` option selects that session's member runs
in creation order, with workflow ID as a tie breaker. The catalog orders sessions
by last recorded run activity and then namespace/ID. The query checks `list` and
current `read` on each matching run before grouping, counts or pagination.

The bounded scan covers the entire exact scope, including uncorrelated runs:
`scan_limit` defaults to 10,000 and cannot exceed it. Overflow fails closed rather
than returning partial counts. Pages contain 1–100 entries (default 20); the public
response remains bounded to 1 MiB. An inaccessible/absent session returns `not_found`
without revealing member IDs or hidden counts.

Cursors bind the instance, caller context, session selection and retained readable
run evidence. Changes in membership, revisions or visibility invalidate old pages
with `stale_cursor`. Advancing wall-clock elapsed durations do not invalidate pages.
The UI clears stale data and offers a first-page refresh. Reads recheck authorization;
a bookmark or cursor grants no access. Restart preserves membership and unchanged
cursor validity.

Counts represent readable runs once each. There are no inferred cross-run token,
charge or duration totals, and parent/child lineage is independent of membership.
Every detail links to the normal run inspector and its existing Usage evidence.
`as_of_unix_ms` is observation freshness; last activity means the latest recorded
member-run update. Neither claims knowledge of external conversation messages.

## Dashboard interaction

- Sessions is a separate read-only navigation destination.
- The catalog shows identity, namespace, readable run count and last recorded activity.
- Session detail shows run states and a chronological member table, with bounded pages.
- Run headers show declared membership and link to session detail.
- Opening a member preserves workspace, session and page context through run tabs,
  step/attempt selection, reload and reconnect; Back to session restores that page.
- Switching workspace clears the previous session selection. Errors, read revocation
  and malformed/stale pages remove previous rows and counts.
- Mobile tables scroll inside their panel. Ordinary links support keyboard use and
  shareable URLs. No session page dispatches commands.

The example host assigns `demo.conversation / september-launch` to two **fresh**
seed fixtures and authorizes only its demo namespace. Existing preview records are
not retagged or reseeded. Uncorrelated runs explain the empty Sessions view honestly.

## Qualification

SDK cases cover trusted submission/replay, namespace/application/tenant/resource/
instance separation, readable counts, catalog/member pagination, stale cursors,
revocation, bounds, child-run separation and PostgreSQL restart. Native compact
projection parity includes both legacy positional rows and session-bearing records.
Host and browser cases cover session/run navigation, all run tabs, copied links,
keyboard/mobile, reconnect, scope changes and stale-page recovery. See
[validation](../validation.md#2026-09-27--ux-08-sessions-and-related-runs) for completed results.
