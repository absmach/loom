# Event retention and cursor expiry

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: implemented D3 checkpoint, 2026-09-18. An opt-in count limit bounds each
workflow's versioned query event stream. Recovery state and command receipts have
a different lifetime and are never evicted by this policy.

## Configuration and atomic retention

Set `event_history_limit: 1000` on the host's Loom instance. The supported range is
1..10,000 events; omission keeps the existing unlimited behavior. The policy is
copied into each newly submitted workflow. Restarting with another limit changes
new workflows only. Existing workflows, including older records without a policy,
keep their original behavior. There is no retrospective pruning or policy-edit API.

For a limit N and workflow revision R, the durable cursor floor advances to
`max(previous_floor, R - N)`. The workflow transition transaction removes versioned
events at or below the floor and commits the floor, new revision, new event, record
changes and command receipt together. Aborted transactions roll back pruning too.
Readers see a coherent floor and event page after current scope/read authorization.
Sequence numbers never restart when events expire. The count policy uses no clock
or background sweep, and applies equally to active and terminal workflows when a
new transition commits. ETS is ephemeral; Mnesia preserves the window across restart.

Before pruning an event associated with a persisted command ID, Loom copies its
sequence, type, timestamp and audit data into that command's private receipt record.
This preserves approval identity, candidate/evidence digests, actor and receipt
references, as well as correction/reconciliation audit details. Public event queries
return only the retained stream. Private receipt audit is not a second public event
query, and receipt authenticity still belongs to the host's durable authority store.

Submissions, idempotency digests/replies, gate/task state, attempts, output, operation
intent, verified results, accounting charges/corrections, unknown reservations,
retry/progress evidence and cancellation fences are retained. Exact command replay
still rechecks authority and returns the original reply. Conflicting reuse of an ID
is still rejected after its event expires. Pruning neither replenishes budget nor
permits another effect execution.

## Query and subscription behavior

Snapshots and event pages expose `event_history`:

| Field | Meaning |
| --- | --- |
| `limit` | Pinned event limit; `null` means unlimited |
| `oldest_cursor` | Last expired sequence; start here to read retained history |
| `latest_cursor` | Current workflow revision |
| `first_available_sequence` | `oldest_cursor + 1` |
| `truncated` | Whether any versioned events expired |

The existing `after_sequence` cursor selects strictly later events in ascending
order. At `oldest_cursor`, the first available event is returned. At `latest_cursor`,
the page is empty and the cursor stays unchanged. Earlier cursors, including zero
after pruning, return `cursor_expired`; cursors above the revision return
`cursor_ahead`. Both errors include workflow ID, `oldest_cursor` and `latest_cursor`.
Unauthorized or wrong-scope reads do not disclose these bounds. Queries never
silently skip missing events or fabricate a complete history.

Event pages may include `types`, a nonempty list of at most 16 event type strings.
Matching occurs before pagination; cursors retain their workflow-sequence meaning.
Unmatched types return an empty page, not a complete-history assertion. Retention
validation still runs before filtering, including when no retained event matches.
The dashboard's [approval history](approval-history.md) uses this filter and clearly
distinguishes expired records from current gate status. Selected decision bookmarks
must match an exact returned sequence; they never fall forward to another decision.

SDK subscriptions retain one unacknowledged page. Retention can advance while the
subscriber processes that page. After acknowledgment, an expired cursor produces
the normal `loom_subscription_error` message and the subscription stops. An invalid
initial cursor returns the error before starting a subscription process.

The consumer chooses recovery: read a fresh authorized snapshot and subscribe from
its revision for future changes, or fetch retained history from `oldest_cursor`.
Deduplicate by workflow and sequence. This is not a durable consumer offset/broker;
the engine does not wait for subscribers before pruning.

The dashboard retries an expired history URL from the returned floor, displays an
explicit earlier-events notice and preserves the run/approval view. A cursor ahead
of storage resets to available history with a separate notice. Subscription expiry
refreshes the snapshot and reconnects; ordinary refresh polling remains available
if concurrent writes expire that fresh cursor too. Catch-up retries are bounded.

## Recovery and limits

The persisted floor is not reconstructed from whichever rows happen to remain.
Fresh-VM tests preserve the exact floor, pinned limit and command audit after abrupt
exit and full backup restoration into a fresh directory, including accounting
corrections, replay and a separate unknown reservation.
Restores must follow the [full backup/restore contract](backup-restore.md): the
floor, events and receipt records belong to the same recovery point. Numeric cursors
carry no database incarnation. `cursor_ahead` detects a cursor beyond restored
history, but cannot detect all stale cursors after rollback and later new writes.
Hosts must discard saved cursors after restoring an older recovery point and obtain
fresh snapshots. This checkpoint does not qualify stale-storage effect replay.

This is a per-workflow event-stream count bound, not a bound on total instance disk
usage. Unversioned diagnostic events, completed workflows, payloads/artifacts,
activities, command receipts/audits, attempts and host ledgers have separate retention
needs. No receipt expiry, workflow deletion, payload archival, time-based retention
or fleet index/throughput claim is introduced. Store scans remain instance-local.
Hosts requiring a complete long-term event transcript must archive it independently;
the SDK subscription alone does not guarantee keeping pace with a small window.

Deterministic qualification covers ETS/Mnesia bounds, ordered pages, scope/revocation,
prune/read races, transactional rollback, approval replay and retained evidence,
configuration defaults/bounds, three fresh Erlang VMs, SDK backpressure/expiry and
LiveView catch-up, approval and reconnect. No provider calls are required.
