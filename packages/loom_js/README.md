# Loom stream client for JavaScript

`loom-stream` follows a Loom run's durable output stream (progress, partial results
or model tokens) from a browser or Node 18+. It has no dependencies and uses `fetch`.

```js
import { followRun, streamRun } from "loom-stream";

const { after, workflowStatus } = await followRun({
  url: "/loom",                 // your host's proxy, or the Loom service URL
  runId,
  token: () => session.loomToken,   // or headers: { ... } for a cookie-based proxy
  onEntry: (entry) => render(entry.channel, entry.data),
});
// The run finished: fetch its result from your backend.

for await (const entry of streamRun({ url, runId, token, after: lastSeen })) {
  lastSeen = entry.sequence;     // persist to resume exactly here after a reload
}
```

Each entry has `sequence`, `channel`, `data`, `step_id`, `attempt_id` and `at_unix_ms`.
Entries are never dropped: everything a run emitted is returned in order, including
entries written before the client connected. After a network error the client
reconnects with exponential backoff and resumes after the last entry it delivered,
so nothing is skipped or repeated. An HTTP error (for example 401 or 403) is thrown
as `LoomStreamError` with `status` and Loom's `code`.

Requests use `GET /v1/runs/{id}/stream` with a long-poll wait (`waitMs`, default
20 s), so new entries arrive within about 100 ms without a persistent connection.
The stream ends once the run has finished and every entry was read. It shows
progress; the run's own output is its result.

Use an application credential with read access to the run. Browsers should not hold
Loom service credentials: route the request through your backend, which
authenticates the user and forwards it, or issue a short-lived scoped token.

## Test

`python3 scripts/check_python_worker.py` runs these tests against a disposable Loom
host together with the Python worker SDK tests (`node --test test/` with `LOOM_URL`).
