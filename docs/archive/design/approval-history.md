# Approval history and candidate navigation

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D6 adds focused navigation for retained host approval decisions. It uses the native
workflow snapshot and event query; it does not infer an approval from a successful
operation, model review, product check or current gate status.

## Reading history

Runs with gates have a compact **Approval history** disclosure below the graph.
Pages contain up to eight `workflow_gate_decided` events, ordered by workflow sequence.
The event query now accepts optional `types`, a list of 1–16 event type strings.
Filtering happens before pagination, so unrelated execution events do not consume
approval-page slots. Omitting the field preserves the existing query and canonical
digest. Cursors remain workflow sequences; switching filters preserves that position.
This is a bounded response using the existing per-workflow event scan, not a new
indexed or fleet-scale audit query.

Gate steps expose their stable `gate_id` in every status. This is the same identity
already used by waiting gates and recorded decisions; existing stored workflows
need no migration. The dashboard maps a decision only to an exact gate ID. Unknown
IDs display a generic gate label and no current-gate link. An actor ID represents
the host-supplied actor, not proof that a human personally evaluated the candidate.

Selecting a decision bookmarks its exact sequence in `decision`, opens its record
and links to the current gate or surrounding event context. The record displays the
recorded actor, outcome, timestamp, policy version, reviewed revision, candidate and
evidence fingerprints, and command ID. Historical fingerprints are never replaced
with current output or fresh product evaluation. All fields are escaped.

`approval_after` pages history independently of `event_after`. A selected decision is
read separately with a one-event filtered query starting immediately before its
sequence; the returned sequence must match exactly. Invalid, non-decision, missing,
future and expired bookmarks show unavailable rather than selecting another record.
History pages may recover a stale cursor with one bounded catch-up query. Selection
never falls forward. Expired-event notices remain visible even on an empty page.

Each refresh re-resolves host access and rechecks native read permission. Revocation
or workspace/instance changes remove prior evidence. Opening, reloading, paging and
reconnecting are reads only: they cannot approve, reject, retry or publish. Browser
disclosure state survives refresh; direct bookmarks open the record on reload.
Oversized bookmark values are rejected rather than truncated into a valid sequence.
Unchanged log/activity filter recovery is a no-op, preserving the decision URL and
its section anchor when LiveView reconnects.

## Candidate evaluations

A waiting approval links to the exact latest completed attempt of each direct
operation dependency. No older attempt is substituted for a running/failed latest
attempt. Those links open the normal authorized attempt evidence and optional
product evidence, keeping artifact permissions separate from workflow reads.

The non-coding fixture's review now includes the recorded candidate draft and its
demo review outcome. It explicitly identifies the deterministic reviewer and leaves
editorial quality Unknown. A fixture's `approved` boolean is not an independent
quality assessment or a host approval command. Loom Code uses the same navigation
to inspect its candidate, validation and recorded Git evidence.

## Limits and verification

This history depends on retained events; it is not a complete durable audit archive
or a reconstruction from idempotency receipts. Native recovery/command receipts
keep their existing retention behavior. Current gate links identify current state,
not the past candidate payload. Historical artifact reconstruction, richer evaluation
provenance/comparison, model/tool activity and usage breakdowns remain separate work.

Native tests exercise filtered pages with intervening events, stable gate identity,
scope and revoked reads on ETS and Mnesia. SDK tests verify the public filter and
passive exact-sequence reads. Host tests cover approvals/rejections, nine-gate
pagination, invalid bookmarks, expired decisions, current evidence links, reconnect
and workspace isolation. Chromium covers keyboard selection, persisted disclosure,
passive reload/reconnect, section links and mobile layout. The shared Code consumer
explicitly rejects a disposable coding candidate, then inspects that history without
publishing. No live model calls or user preview mutations are needed.

Manual check: open the existing **Release notes · September** run, expand
**Approval history**, select **Approved · accept**, then use **View current gate**
and **View event context**. Bookmark and reload the record. For candidate navigation,
start one sample run manually, select its waiting approval, and use **Inspect review ·
recorded attempt**. No recurring schedule is needed.
