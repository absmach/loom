// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// watchRun and the React hooks against a scripted fetch: snapshots refresh until
// the run finishes, stream entries arrive in order, and unmounting stops it all.
import { test } from "node:test";
import assert from "node:assert/strict";
import { register } from "node:module";
import { watchRun } from "../src/index.js";

register(new URL("./react_loader.mjs", import.meta.url));

function scripted({ statuses, pages }) {
  const calls = [];
  const fetch = async (url, init) => {
    calls.push({ url, auth: init.headers.authorization });
    const path = new URL(url).pathname;
    const body = path.endsWith("/stream")
      ? pages.shift() ?? { entries: [], next_after: 0, complete: true }
      : { workflow_id: "wf-1", status: statuses.length > 1 ? statuses.shift() : statuses[0], steps: [] };
    return new Response(JSON.stringify(body), { status: 200, headers: { "content-type": "application/json" } });
  };
  return { fetch, calls };
}

const entry = (sequence, channel, data) => ({ sequence, channel, data, at_unix_ms: sequence });

test("watchRun refreshes the run until it finishes and collects stream entries", async () => {
  const { fetch, calls } = scripted({
    statuses: ["running", "running", "completed"],
    pages: [
      { entries: [entry(1, "log", "a"), entry(2, "tokens", "b")], next_after: 2, complete: false },
      { entries: [entry(3, "log", "c")], next_after: 3, complete: true },
    ],
  });
  const updates = [];
  const final = await watchRun({
    url: "http://loom.test", runId: "wf-1", token: "loom-read.x", channels: ["log"], pollMs: 1, fetch,
    onUpdate: (s) => updates.push(s),
  });
  assert.equal(final.finished, true);
  assert.equal(final.run.status, "completed");
  assert.deepEqual(final.entries.map((e) => e.data), ["a", "c"]);
  assert.ok(updates.length >= 3);
  assert.ok(calls.every((c) => c.auth === "Bearer loom-read.x"));
});

test("a forbidden run ends the watch with its error", async () => {
  const fetch = async () => new Response(JSON.stringify({ error: { code: "forbidden" } }), { status: 403 });
  const final = await watchRun({ url: "http://loom.test", runId: "wf-1", token: "t", stream: false, fetch });
  assert.equal(final.finished, true);
  assert.equal(final.error.status, 403);
});

test("useRun follows a run and stops when unmounted", async () => {
  const react = await import("./fake_react.js");
  const { useRun } = await import("../src/react.js");
  const { fetch } = scripted({ statuses: ["running", "completed"], pages: [{ entries: [entry(1, "log", "hi")], next_after: 1, complete: true }] });
  const options = { url: "http://loom.test", token: "loom-read.x", pollMs: 1, fetch };
  assert.equal(react.render(() => useRun("wf-1", options)).run, null);
  let state;
  for (let i = 0; i < 100 && !state?.finished; i++) {
    await new Promise((r) => setTimeout(r, 5));
    state = react.render(() => useRun("wf-1", options));
  }
  assert.equal(state.run.status, "completed");
  assert.deepEqual(state.entries.map((e) => e.data), ["hi"]);
  react.unmount();
});
