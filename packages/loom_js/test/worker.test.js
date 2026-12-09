// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// End-to-end worker tests against a running Loom host (set LOOM_URL; see
// scripts/check_python_worker.py). They mirror the Python SDK's integration tests.
import { test, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { Client, Worker, fileBlobStore, isOffloaded, offloadingCodec, replay } from "../src/index.js";
import { CRASH_EXIT, HANDLERS } from "./agent_handlers.js";

const LOOM_URL = process.env.LOOM_URL;
const skip = !LOOM_URL;
const quiet = { info() {}, warn() {}, error() {} };
const rand = () => Math.random().toString(16).slice(2, 10);

let app;
let worker;
let dir;
let log;

beforeEach(() => {
  if (skip) return;
  app = new Client({ url: LOOM_URL, token: "app" });
  worker = new Worker(new Client({ url: LOOM_URL, token: "worker" }), HANDLERS, { name: `js-${rand()}`, logger: quiet });
  dir = mkdtempSync(join(tmpdir(), "loom-js-calls-"));
  log = join(dir, "calls");
  writeFileSync(log, "");
});

afterEach(() => {
  if (dir) rmSync(dir, { recursive: true, force: true });
});

async function submit(mode) {
  const id = `js-${mode}-${rand()}`;
  const reply = await app.submit({ command_id: id, workflow: "research", version: "1", host_run_id: id, input: { mode, log } });
  return reply.workflow_id;
}

async function runUntil(runId, status, timeoutMs = 60_000) {
  const deadline = Date.now() + timeoutMs;
  let run;
  while (Date.now() < deadline) {
    await worker.runOnce();
    run = await app.getRun(runId);
    if (run.status === status) return run;
    await new Promise((r) => setTimeout(r, 100));
  }
  assert.fail(`run stayed ${run?.status}, expected ${status}`);
}

const calls = () => readFileSync(log, "utf8").split("\n").filter(Boolean).map((line) => line.split(" ")[0]);
const byNumber = (run) => [...run.steps[0].attempts].sort((a, b) => a.number - b.number);
const FULL = ["answer", "plan", "search/0", "search/1"];

test("a killed worker is replaced and no call is repeated", { skip, timeout: 120_000 }, async () => {
  const runId = await submit("kill");
  const doomed = spawnSync(process.execPath, [fileURLToPath(new URL("./crashing_worker.js", import.meta.url))],
    { env: { ...process.env, LOOM_URL }, timeout: 60_000 });
  assert.equal(doomed.status, CRASH_EXIT);
  assert.deepEqual(calls(), ["plan", "search/0", "search/1"]);

  // Loom notices the lapsed lease (at most 30 s) and starts attempt 2.
  const run = await runUntil(runId, "completed", 75_000);
  assert.deepEqual(calls().sort(), FULL);
  const attempts = byNumber(run);
  assert.equal(attempts[0].retry.reason, "worker_lost");
  assert.equal(attempts.at(-1).status, "completed");
  assert.deepEqual(run.steps[0].output.plan, { called: "plan" });
});

test("the run client drives runs end to end", { skip, timeout: 60_000 }, async () => {
  const tag = `client-${rand()}`;
  const id = `js-client-${rand()}`;
  const body = { command_id: id, workflow: "research", version: "1", host_run_id: id, input: { mode: "wait", log }, tags: [tag] };
  const { workflow_id: run } = await app.submit(body);
  assert.equal((await app.submit(body)).workflow_id, run);
  const deadline = Date.now() + 10_000;
  let state = await app.getRun(run);
  while (state.steps[0].status !== "waiting_signal" && Date.now() < deadline) {
    await worker.runOnce();
    state = await app.getRun(run);
  }
  // No revision named: the client reads the current one.
  await app.signal(run, { command_id: "approve", step_id: "agent", signal_name: "approved", value: { by: "client" } });
  await runUntil(run, "completed", 20_000);
  const done = await app.waitFor(run, { timeoutMs: 5_000 });
  assert.deepEqual(done.steps[0].output, { signalled: true, value: { by: "client" } });
  assert.ok((await app.events(run)).events.some((e) => e.type === "workflow_submitted"));
  assert.ok((await app.journal(run, "agent")).entries.some((e) => e.key === "approval"));
  assert.deepEqual((await app.listRuns({ tag })).workflows.map((r) => r.workflow_id), [run]);

  const { workflow_id: again } = await app.replay(run, { command_id: `${id}-again` });
  await app.cancel(again, { command_id: "stop", reason: "not needed" });
  assert.equal((await app.waitFor(again, { timeoutMs: 10_000 })).status, "cancelled");
});

test("a handler error recovers at once", { skip }, async () => {
  const started = Date.now();
  await runUntil(await submit("raise"), "completed", 20_000);
  assert.ok(Date.now() - started < 15_000);
  assert.deepEqual(calls().sort(), FULL);
});

test("sleep frees the worker and resumes", { skip }, async () => {
  const run = await runUntil(await submit("sleep"), "completed", 20_000);
  assert.deepEqual(calls(), ["before", "after"]);
  assert.deepEqual(byNumber(run).map((a) => a.status), ["yielded", "completed"]);
});

test("wait resumes with the signal value", { skip }, async () => {
  const runId = await submit("wait");
  let run = await runUntil(runId, "running", 10_000);
  const deadline = Date.now() + 10_000;
  while (run.steps[0].status !== "waiting_signal" && Date.now() < deadline) {
    await worker.runOnce();
    run = await app.getRun(runId);
  }
  assert.equal(run.steps[0].yield.signal_name, "approved");
  await app.signal(runId, { command_id: "approve", expected_revision: run.revision, step_id: "agent",
    signal_name: "approved", value: { by: "reviewer" } });
  const done = await runUntil(runId, "completed", 20_000);
  assert.deepEqual(done.steps[0].output, { signalled: true, value: { by: "reviewer" } });
});

test("schedules and event triggers are managed from the client", { skip }, async () => {
  const sid = `js-sched-${rand()}`;
  // A day ahead and paused: only the trigger starts a run, on the push workflow.
  const later = Date.now() + 86_400_000;
  const body = { command_id: `${sid}-create`, schedule_id: sid, workflow: "push_research", version: "1",
    input: { mode: "ok", id: sid }, interval_ms: 3_600_000, start_at_unix_ms: later, enabled: false };
  assert.equal((await app.createSchedule(body)).revision, 1);
  assert.equal((await app.schedule(sid)).enabled, false);
  assert.equal((await app.setSchedule(sid, { command_id: `${sid}-on`, enabled: true, reason: "go" })).enabled, true);
  await app.triggerSchedule(sid, { command_id: `${sid}-now`, reason: "now" });
  assert.equal((await app.scheduleResult(`${sid}-now`)).operation, "trigger_schedule");
  const deadline = Date.now() + 10_000;
  while (!(await app.scheduleHistory(sid)).occurrences.length && Date.now() < deadline) await new Promise((r) => setTimeout(r, 100));
  assert.ok((await app.scheduleHistory(sid)).occurrences.length > 0);
  assert.ok((await app.schedules({ limit: 100 })).schedules.some((s) => s.schedule_id === sid));
  assert.ok("entries" in (await app.scheduledRuns({ limit: 10 })));
  assert.equal((await app.setSchedule(sid, { command_id: `${sid}-off`, enabled: false, reason: "stop" })).enabled, false);

  const tid = `js-trigger-${rand()}`;
  await app.createEventTrigger({ command_id: `${tid}-create`, trigger_id: tid, event_type: "test.paid", workflow: "push_research",
    version: "1", input: { mode: "ok", id: tid }, filter: [{ path: ["amount"], gte: 100 }] });
  assert.ok((await app.eventTriggers()).event_triggers.some((t) => t.trigger_id === tid));
  assert.equal((await app.setEventTrigger(tid, { command_id: `${tid}-off`, enabled: false, reason: "stop" })).enabled, false);
  assert.equal((await app.eventTrigger(tid)).enabled, false);
});

test("map and fanOut run once across attempts", { skip }, async () => {
  const run = await runUntil(await submit("map"), "completed", 30_000);
  const output = run.steps[0].output;
  assert.deepEqual([output.first, output.again], [[10, 20, 30, 40], [10, 20, 30, 40]]);
  assert.deepEqual(output.kids, [{ leaf: { echo: 1 } }, { leaf: { echo: 2 } }]);
  assert.deepEqual(calls().filter((c) => c.startsWith("look/")).sort(), ["look/1", "look/2", "look/3", "look/4"]);
});

test("large payloads are offloaded to the blob store", { skip }, async () => {
  const codec = offloadingCodec({ store: fileBlobStore(mkdtempSync(join(tmpdir(), "loom-blobs-"))), thresholdBytes: 1024 });
  const bigApp = new Client({ url: LOOM_URL, token: "app", codec });
  const bigWorker = new Worker(new Client({ url: LOOM_URL, token: "worker" }), HANDLERS, { name: `js-big-${rand()}`, logger: quiet, codec });
  const doc = "lorem ipsum ".repeat(25_000);
  const id = `big-${rand()}`;
  const { workflow_id: runId } = await bigApp.submit({ command_id: id, workflow: "research", version: "1", host_run_id: id,
    input: { mode: "big", doc, log } });
  const deadline = Date.now() + 20_000;
  while ((await app.getRun(runId)).status !== "completed" && Date.now() < deadline) await bigWorker.runOnce();
  assert.deepEqual((await bigApp.getRun(runId)).steps[0].output, { length: doc.length, doc: doc.toUpperCase() });
  // Loom holds references only.
  assert.ok(isOffloaded((await app.getRun(runId)).steps[0].output));
  assert.ok(isOffloaded((await app.journal(runId, "agent")).entries[0].result));
});

test("a recorded run is replayed against changed code", { skip }, async () => {
  const runId = await submit("replay");
  await runUntil(runId, "completed", 20_000);
  const before = calls().length;
  const same = await replay(app, runId, "agent", HANDLERS["agent.research"][1]);
  assert.deepEqual([same.status, same.completed, same.requested], ["ok", true, ["search", "charge"]]);
  const changed = await replay(app, runId, "agent", async (ctx) => {
    await ctx.step("search", "read_only", () => 1, { input: { q: "café ☕", limit: 3 } });
  });
  assert.deepEqual([changed.status, changed.divergences[0].reason], ["diverged", "input_changed"]);
  const renamed = await replay(app, runId, "agent", async (ctx) => {
    await ctx.step("lookup", "read_only", () => 1);
  });
  assert.deepEqual([renamed.status, renamed.divergences[0].key, renamed.divergences[0].reason],
    ["diverged", "lookup", "not_recorded"]);
  assert.equal(calls().length, before);
});

test("a call retries by its own policy", { skip }, async () => {
  const runId = await submit("retry");
  const done = await runUntil(runId, "completed", 30_000);
  assert.deepEqual(done.steps[0].output, { quick: "quick", slow: "slow" });
  const runs = calls().filter((c) => c === "quick" || c === "slow");
  assert.deepEqual([runs.filter((c) => c === "quick").length, runs.filter((c) => c === "slow").length], [3, 2]);
  const entries = Object.fromEntries((await app.journal(runId, "agent")).entries.map((e) => [e.key, e]));
  assert.deepEqual([entries.quick.tries, entries.slow.tries, entries["slow#retry"].kind], [2, 1, "retry"]);
});

test("a question is answered by a person", { skip }, async () => {
  const runId = await submit("question");
  let run = await runUntil(runId, "running", 10_000);
  const deadline = Date.now() + 10_000;
  while (!(run.questions ?? []).length && Date.now() < deadline) {
    await worker.runOnce();
    run = await app.getRun(runId);
  }
  assert.deepEqual(run.questions[0].question, { amount: 120 });
  await assert.rejects(app.answer(runId, { command_id: "bad", step_id: "agent", answer: {} }),
    (e) => e.code === "answer_schema_mismatch");
  await app.answer(runId, { command_id: "yes", step_id: "agent", key: "refund", answer: { approved: true } });
  const done = await runUntil(runId, "completed", 20_000);
  assert.deepEqual(done.steps[0].output, { answered: true, answer: { approved: true } });
});

test("spawn and join children", { skip }, async () => {
  const output = (await runUntil(await submit("spawn"), "completed", 30_000)).steps[0].output;
  assert.deepEqual(output["leaf/1"], { leaf: { echo: 1 } });
  assert.deepEqual(output["leaf/2"], { leaf: { echo: 2 } });
});

test("the stream is ordered and ends with the run", { skip }, async () => {
  const runId = await submit("stream");
  await runUntil(runId, "completed", 20_000);
  const entries = [];
  for await (const entry of app.follow(runId, { waitMs: 0 })) entries.push(entry);
  assert.deepEqual(entries.map((e) => e.data.text), ["Hel", "lo", "!"]);
  assert.deepEqual(entries.map((e) => e.sequence), [1, 2, 3]);
});

test("a request sent before the step waits is queued for its wait", { skip }, async () => {
  const runId = await submit("ask");
  // No worker has run the step yet: the request waits in the step's queue.
  const asking = app.sendRequest(runId, { requestId: `early-${rand()}`, stepId: "agent", name: "question",
    value: { q: "early" }, timeoutMs: 20_000 }).then((value) => ({ value }), (error) => ({ error }));
  await new Promise((resolve) => setTimeout(resolve, 300));
  const stop = new AbortController();
  const background = worker.run({ signal: stop.signal, pollMs: 50 });
  try {
    assert.deepEqual(await asking, { value: { answer: "EARLY" } });
  } finally {
    stop.abort();
    await background;
  }
});

test("a request gets the step's response, and the same request ID gets it again", { skip }, async () => {
  const runId = await submit("ask");
  const deadline = Date.now() + 10_000;
  while (Date.now() < deadline) {
    await worker.runOnce();
    if ((await app.getRun(runId)).steps[0].status === "waiting_signal") break;
  }
  const stop = new AbortController();
  const background = worker.run({ signal: stop.signal, pollMs: 50 });
  try {
    const request = { requestId: `r-${rand()}`, stepId: "agent", name: "question", value: { q: "hi" }, timeoutMs: 15_000 };
    assert.deepEqual(await app.sendRequest(runId, request), { answer: "HI" });
    assert.deepEqual(await app.sendRequest(runId, request), { answer: "HI" });
  } finally {
    stop.abort();
    await background;
  }
});

test("message-with-start starts the key's run and then messages it", { skip }, async () => {
  const key = `js-chat-${rand()}`;
  const body = { key, workflow: "research", version: "1", host_run_id: key, input: { mode: "chat", log } };
  const first = await app.messageWithStart({ ...body, message_id: "a", value: "hello" });
  const again = await app.messageWithStart({ ...body, message_id: "b", value: "again" });
  assert.deepEqual([first.started, again.started, again.workflow_id, again.sequence], [true, false, first.workflow_id, 2]);
  const run = await runUntil(first.workflow_id, "completed", 30_000);
  assert.deepEqual(run.steps[0].output, { heard: ["hello", "again"] });
});

test("a query is answered by the running step", { skip, timeout: 60_000 }, async () => {
  const runId = await submit("progress");
  const handled = (async () => {
    for (let i = 0; i < 100; i++) {
      if ((await worker.runOnce()) > 0) return;
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
  })();
  let answer = null;
  for (const deadline = Date.now() + 30_000; Date.now() < deadline && answer === null;) {
    try {
      answer = await app.query(runId, "progress", { q: 1 }, { timeoutMs: 3000 });
    } catch (error) {
      if (error.code !== "query_unavailable") throw error;
      await new Promise((resolve) => setTimeout(resolve, 200));
    }
  }
  assert.deepEqual(answer.echo, { q: 1 });
  await assert.rejects(app.query(runId, "nope", null, { timeoutMs: 3000 }), (e) => e.code === "unknown_query");
  await app.sendMessage(runId, { message_id: "stop", value: true });
  await handled;
  assert.equal((await runUntil(runId, "completed", 20_000)).status, "completed");
});

test("a non-retryable failure is final", { skip }, async () => {
  const run = await runUntil(await submit("final"), "failed", 20_000);
  assert.equal(run.steps[0].attempts.length, 1);
});

test("bulk submission accepts every valid item and replays by command ID", { skip }, async () => {
  const id = `js-bulk-${rand()}`;
  const item = (n) => ({ command_id: `${id}-${n}`, workflow: "research", version: "1", host_run_id: `${id}-${n}`,
    input: { mode: "stream", log } });
  const first = await app.submitMany([item(1), item(2), { ...item(3), workflow: "missing" }]);
  assert.deepEqual(first.runs.map((r) => r.status), ["accepted", "accepted", "rejected"]);
  const again = await app.submitMany([item(1), item(2)]);
  assert.deepEqual(again.runs.map((r) => r.workflow_id), first.runs.slice(0, 2).map((r) => r.workflow_id));
  for (const run of first.runs.slice(0, 2)) await runUntil(run.workflow_id, "completed", 20_000);
});
