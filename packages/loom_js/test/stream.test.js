// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Runs against a Loom host started by scripts/check_python_worker.py (LOOM_URL).
// The test plays the remote worker itself through the worker routes, while the
// client follows the stream concurrently.
import { test } from "node:test";
import assert from "node:assert/strict";
import { followRun, streamRun } from "../src/index.js";

const URL = process.env.LOOM_URL;

async function call(token, method, path, body) {
  const response = await fetch(`${URL}${path}`, {
    method,
    headers: { authorization: `Bearer ${token}`, "content-type": "application/json", accept: "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const payload = await response.json();
  if (!response.ok) throw new Error(`${path}: ${response.status} ${JSON.stringify(payload)}`);
  return payload;
}

async function claimRun(runId) {
  for (let i = 0; i < 100; i++) {
    const page = await call("worker", "POST", "/v1/worker/pending", { workflow_id: runId });
    if (page.attempts.length) {
      const identity = { workflow_id: runId, attempt_id: page.attempts[0].attempt_id, claim_id: `js-${runId}` };
      await call("worker", "POST", "/v1/worker/claim", identity);
      await call("worker", "POST", "/v1/worker/start", identity);
      return identity;
    }
    await new Promise((r) => setTimeout(r, 50));
  }
  throw new Error("no attempt to claim");
}

test("follows a live run, resumes from a cursor and ends with the run", { skip: !URL }, async () => {
  const id = `js-${Date.now()}`;
  const { workflow_id: runId } = await call("app", "POST", "/v1/runs", {
    command_id: id, workflow: "research", version: "1", host_run_id: id, input: { mode: "js" },
  });

  const seen = [];
  const following = followRun({ url: URL, runId, token: "app", waitMs: 2000, onEntry: (e) => seen.push(e.data.text) });

  const identity = await claimRun(runId);
  for (const text of ["Hel", "lo", "!"]) {
    await call("worker", "POST", "/v1/worker/stream_emit", { ...identity, channel: "tokens", data: { text } });
    await new Promise((r) => setTimeout(r, 50));
  }
  await call("worker", "POST", "/v1/worker/complete",
    { ...identity, outcome: "completed", output: { text: "Hello!" }, receipt_ref: "js" });

  const done = await following;
  assert.deepEqual(seen, ["Hel", "lo", "!"]);
  assert.equal(done.after, 3);
  assert.equal(done.workflowStatus, "completed");

  const resumed = [];
  for await (const entry of streamRun({ url: URL, runId, token: () => "app", after: 1, waitMs: 0 })) {
    resumed.push(entry.sequence);
  }
  assert.deepEqual(resumed, [2, 3]);
});

test("a rejected credential is reported, not retried forever", { skip: !URL }, async () => {
  await assert.rejects(
    async () => { for await (const _ of streamRun({ url: URL, runId: "missing", token: "nobody", waitMs: 0 })) {} },
    (error) => error.status === 401,
  );
});
