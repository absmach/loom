// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Journal, completion and transport semantics against fakes (no server needed).
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  Client, Context, EffectUncertain, Failed, LoomError, Result, StepError, StepFailure, TransportError, UnresolvedEffect, Worker, Yield,
  isYield, runHandler, ContinueAsNew, aesGcmCodec, replay, fileBlobStore, isOffloaded, offloadingCodec,
} from "../src/index.js";

class FakeClient {
  constructor(replies = [], route = {}) {
    this.replies = [...replies];
    this.route = route;
    this.calls = [];
  }
  async post(path, body) {
    this.calls.push([path, body]);
    if (this.route[path]) return this.route[path](body);
    const reply = this.replies.length ? this.replies.shift() : {};
    if (reply instanceof Error) throw reply;
    return reply;
  }
}

const IDENTITY = { workflow_id: "w", attempt_id: "a", claim_id: "c" };
const quiet = { info() {}, warn() {}, error() {} };

test("a recorded step is reused without running", async () => {
  const ctx = new Context(new FakeClient([{ state: "completed", result: { x: 1 } }]), IDENTITY, {});
  assert.deepEqual(await ctx.step("plan", "billable", () => assert.fail("ran again")), { x: 1 });
});

test("a paused run ends the attempt at a call, which does not run", async () => {
  const ctx = new Context(new FakeClient([{ state: "yield" }]), IDENTITY, {});
  await assert.rejects(ctx.step("charge", "idempotent_mutation", () => assert.fail("ran while paused")), isYield);
  assert.equal(ctx.yielded, "charge");
});

test("a new step runs once and commits its result", async () => {
  const client = new FakeClient([{ state: "new" }, { state: "completed" }]);
  const ctx = new Context(client, IDENTITY, {});
  assert.deepEqual(await ctx.step("plan", "read_only", async () => [1, 2], { input: { q: 1 } }), [1, 2]);
  assert.deepEqual(client.calls[0], ["/v1/worker/journal_begin", { ...IDENTITY, key: "plan", effect: "read_only", input: { q: 1 } }]);
  assert.deepEqual(client.calls[1], ["/v1/worker/journal_commit", { ...IDENTITY, key: "plan", outcome: "completed", result: [1, 2] }]);
});

test("the first run returns the result as Loom recorded it, as a replay will", async () => {
  // Loom sends back what it recorded: keys in its order, no undefined fields.
  const echo = (body) => ({ state: body.outcome, result: JSON.parse(JSON.stringify(body.result, Object.keys(body.result).sort())) });
  const client = new FakeClient([{ state: "new" }], { "/v1/worker/journal_commit": echo });
  const first = await new Context(client, IDENTITY, {}).step("plan", "read_only", () => ({ b: 1, a: 2, gone: undefined }));
  assert.deepEqual(Object.keys(first), ["a", "b"]);
  const replayed = await new Context(new FakeClient([{ state: "completed", result: echo(client.calls[1][1]).result }]), IDENTITY, {})
    .step("plan", "read_only", () => assert.fail("ran again"));
  assert.equal(JSON.stringify(replayed), JSON.stringify(first));
  // A failure recorded by the code comes back as recorded too.
  const failing = new FakeClient([{ state: "new" }], { "/v1/worker/journal_commit": () => ({ state: "failed", result: { code: 1 } }) });
  await assert.rejects(new Context(failing, IDENTITY, {}).step("f", "read_only", () => { throw new StepFailure({ code: 1, extra: undefined }); }),
    (e) => e instanceof StepError && JSON.stringify(e.result) === '{"code":1}');
  // A server before 0.5 sends no result back: the value given is returned.
  const old = new FakeClient([{ state: "new" }, { state: "completed" }]);
  assert.deepEqual(await new Context(old, IDENTITY, {}).step("p", "read_only", () => ({ b: 1 })), { b: 1 });
});

test("with a codec, the recorded result is decoded; an offloaded one is not fetched again", async () => {
  let gets = 0;
  const blobs = new Map();
  const store = { async put(k, v) { blobs.set(k, v); }, async get(k) { gets += 1; return blobs.get(k); } };
  const codec = offloadingCodec({ store, thresholdBytes: 256, inner: aesGcmCodec({ keys: { k: new Uint8Array(32) }, current: "k" }) });
  const big = { text: "x".repeat(1000), b: 1, a: 2 };
  const client = new FakeClient([{ state: "new" }], { "/v1/worker/journal_commit": (body) => ({ state: "completed", result: body.result }) });
  const ctx = new Context(client, IDENTITY, {});
  ctx.codec = codec;
  assert.deepEqual(await ctx.step("big", "read_only", () => big), big);
  assert.ok(isOffloaded(client.calls[1][1].result));
  assert.equal(gets, 0);
  const small = new FakeClient([{ state: "new" }], { "/v1/worker/journal_commit": (body) => ({ state: "completed", result: body.result }) });
  const smallCtx = new Context(small, IDENTITY, {});
  smallCtx.codec = codec;
  assert.deepEqual(await smallCtx.step("s", "read_only", () => ({ b: 1, a: 2 })), { b: 1, a: 2 });
});

test("a step failure is recorded and raised; other errors leave the entry open", async () => {
  const client = new FakeClient([{ state: "new" }, { state: "failed" }, { state: "new" }]);
  const ctx = new Context(client, IDENTITY, {});
  await assert.rejects(ctx.step("call", "billable", () => { throw new StepFailure({ code: 429 }); }),
    (e) => e instanceof StepError && e.result.code === 429);
  assert.equal(client.calls[1][1].outcome, "failed");
  await assert.rejects(ctx.step("other", "read_only", () => { throw new RangeError("boom"); }), RangeError);
  assert.equal(client.calls.length, 3);
  await assert.rejects(new Context(new FakeClient([{ state: "failed", result: "r" }]), IDENTITY, {})
    .step("k", "read_only", () => 1), StepError);
});

test("an unknown effect is rejected locally", async () => {
  const client = new FakeClient();
  await assert.rejects(new Context(client, IDENTITY, {}).step("k", "magic", () => 1), TypeError);
  assert.equal(client.calls.length, 0);
});

test("pauses yield the first time, then return", async () => {
  await assert.rejects(new Context(new FakeClient([{ state: "yield" }]), IDENTITY, {}).sleep("nap", 10), isYield);
  const done = new Context(new FakeClient([{ state: "completed", result: { ok: 1 }, wait_outcome: "signalled" }]), IDENTITY, {});
  assert.deepEqual(await done.wait("w", "go", 10), { signalled: true, value: { ok: 1 } });
  const timed = new Context(new FakeClient([{ state: "completed", result: null, wait_outcome: "timed_out" }]), IDENTITY, {});
  assert.deepEqual(await timed.wait("w", "go", 10), { signalled: false, value: null });
  const spawned = new Context(new FakeClient([{ state: "completed", result: { workflow_id: "child" } }]), IDENTITY, {});
  assert.equal(await spawned.spawn("s", "leaf", { n: 1 }), "child");
  const client = new FakeClient([{ state: "completed", result: { workflow_id: "bg" } }, { state: "completed", result: { workflow_id: "fg" } }]);
  const both = new Context(client, IDENTITY, {});
  assert.equal(await both.spawn("bg", "leaf", null, { detached: true }), "bg");
  assert.equal(await both.spawn("fg", "leaf"), "fg");
  assert.equal(client.calls[0][1].detached, true);
  assert.equal("detached" in client.calls[1][1], false);
});

async function complete(handler, replies = []) {
  const done = [];
  const client = new FakeClient(replies, {
    "/v1/worker/claim": () => ({ envelope: { operation: "op", operation_version: "1", input: { workflow: { n: 2 } } } }),
    "/v1/worker/complete": (body) => { done.push(body); return {}; },
  });
  const worker = new Worker(client, { op: { 1: handler } }, { name: "t", logger: quiet });
  assert.equal(await worker.handle({ workflow_id: "w", attempt_id: "a" }), true);
  return { completion: done[0], client };
}

test("offloadingCodec stores large values, checks them and keeps small ones inline", async () => {
  const { mkdtempSync, writeFileSync, readFileSync } = await import("node:fs");
  const { tmpdir } = await import("node:os");
  const { join } = await import("node:path");
  const dir = mkdtempSync(join(tmpdir(), "loom-blob-"));
  const codec = offloadingCodec({ store: fileBlobStore(dir), thresholdBytes: 256 });
  const fixture = { text: "x".repeat(1000), b: 1, a: [1, 2] };
  const sha = "2bcad76e88a4bbeddd5c0b30b05d7af0402012e3e61ca9baaf222300add9cee4";
  assert.deepEqual(await codec.encode({ small: 1 }), { small: 1 });
  const ref = await codec.encode(fixture);
  assert.ok(isOffloaded(ref));
  assert.deepEqual(ref["loom:offloaded"], { v: 1, sha256: sha, size: 1027 });
  assert.deepEqual(await codec.encode({ a: [1, 2], b: 1, text: "x".repeat(1000) }), ref);
  assert.deepEqual(await codec.encode(ref), ref);
  assert.deepEqual(await codec.decode({ out: [ref, 2] }), { out: [fixture, 2] });
  assert.throws(() => offloadingCodec({ store: fileBlobStore(dir), thresholdBytes: 100 }), TypeError);

  writeFileSync(join(dir, sha), '{"text":"tampered"}');
  await assert.rejects(offloadingCodec({ store: fileBlobStore(dir), thresholdBytes: 256 }).decode(ref), /digest/);

  const key = new Uint8Array(32).map((_, i) => i);
  const sealed = offloadingCodec({ store: fileBlobStore(dir), thresholdBytes: 256, inner: aesGcmCodec({ keys: { k1: key }, current: "k1" }) });
  const secret = { secret: "card 4242 ".repeat(100) };
  const secretRef = await sealed.encode(secret);
  const stored = readFileSync(join(dir, secretRef["loom:offloaded"].sha256), "utf8");
  assert.ok(stored.includes("loom:encrypted") && !stored.includes("4242"));
  assert.deepEqual(await sealed.decode(secretRef), secret);
});

test("an attempt Loom says is lost is abandoned without a completion", async () => {
  const done = [];
  const client = new FakeClient([], {
    "/v1/worker/claim": () => ({ envelope: { operation: "op", operation_version: "1", input: {} } }),
    "/v1/worker/journal_begin": () => { throw new LoomError(409, "lease_expired"); },
    "/v1/worker/complete": (body) => { done.push(body); return {}; },
  });
  const worker = new Worker(client, { op: { 1: (ctx) => ctx.step("charge", "idempotent_mutation", () => 1) } },
    { name: "t", logger: quiet });
  assert.equal(await worker.handle({ workflow_id: "w", attempt_id: "a" }), true);
  assert.deepEqual(done, []);
});

test("handler results map to completion outcomes", async () => {
  assert.deepEqual((await complete((ctx) => ({ double: ctx.workflowInput.n * 2 }))).completion,
    { workflow_id: "w", attempt_id: "a", claim_id: "t-a", outcome: "completed", output: { double: 4 }, receipt_ref: "loom-js:a" });
  assert.equal((await complete(() => new Result({ ok: 1 }, "rcpt-9"))).completion.receipt_ref, "rcpt-9");
  assert.equal((await complete(() => undefined)).completion.output, null);

  const failed = (await complete(() => { throw new Failed({ reason: "bad" }, { retryable: false, retryAfterMs: 50 }); })).completion;
  assert.deepEqual([failed.outcome, failed.output, failed.retryable, failed.retry_after_ms], ["failed", { reason: "bad" }, false, 50]);
  assert.equal("retryable" in (await complete(() => { throw new Failed(); })).completion, false);

  const crashed = (await complete(() => { throw new Error("lost"); })).completion;
  assert.deepEqual([crashed.outcome, crashed.output], ["uncertain", { reason: "executor_failed" }]);
});

test("a swallowed Yield still ends the attempt as yielded and blocks later journal calls", async () => {
  const { completion, client } = await complete(async (ctx) => {
    try {
      await ctx.sleep("nap", 100);
    } catch {
      // A careless catch-all.
    }
    await ctx.step("after", "read_only", () => 1).catch(() => null);
    return { finished: true };
  }, [{}, { state: "yield" }]);
  assert.deepEqual([completion.outcome, completion.receipt_ref], ["yielded", "loom:yield:nap"]);
  assert.equal(client.calls.filter(([p]) => p === "/v1/worker/journal_begin").length, 1);
});

test("labels and the instance go with discovery and claims; a refused claim is skipped", async () => {
  const client = new FakeClient([
    { attempts: [{ workflow_id: "w", attempt_id: "a" }], scan_complete: false, after_id: "a" },
    { attempts: [{ workflow_id: "w", attempt_id: "b" }], scan_complete: true },
    new LoomError(409, "placement_mismatch"),
    new LoomError(409, "claim_conflict"),
  ]);
  const worker = new Worker(client, { op: { 1: () => null } }, { name: "w-1", labels: { gpu: "a100" }, buildId: "v7", logger: quiet });
  assert.equal(await worker.runOnce(), 0);
  const [discover, page2, claim] = client.calls.map(([path, body]) => ({ path, ...body }));
  assert.deepEqual([discover.path, discover.labels, discover.worker_instance, discover.operations],
    ["/v1/worker/discover", { gpu: "a100" }, "w-1", [{ operation: "op", version: "1" }]]);
  assert.equal(page2.after_id, "a");
  assert.deepEqual([claim.path, claim.labels, claim.worker_instance], ["/v1/worker/claim", { gpu: "a100" }, "w-1"]);
  assert.deepEqual([discover.build_id, claim.build_id], ["v7", "v7"]);
  const unversioned = new Worker(client, { op: { 1: () => null } }, { logger: quiet });
  assert.equal("build_id" in unversioned.placement, false);
});

test("concurrency bounds how many attempts run at once", async () => {
  let active = 0;
  let peak = 0;
  const attempts = ["a", "b", "c", "d", "e"].map((id) => ({ workflow_id: "w", attempt_id: id }));
  const client = new FakeClient([], {
    "/v1/worker/discover": () => ({ attempts, scan_complete: true }),
    "/v1/worker/claim": () => ({ envelope: { operation: "op", operation_version: "1" } }),
  });
  const handler = async () => {
    peak = Math.max(peak, ++active);
    await new Promise((r) => setTimeout(r, 20));
    active -= 1;
    return null;
  };
  assert.equal(await new Worker(client, { op: { 1: handler } }, { concurrency: 2, logger: quiet }).runOnce(), 5);
  assert.equal(peak, 2);
});

test("cancellation and a lost lease abort ctx.signal", async () => {
  const make = async (heartbeat) => {
    const done = [];
    const client = new FakeClient([], {
      "/v1/worker/claim": () => ({ envelope: { operation: "op", operation_version: "1" }, lease_ms: 300 }),
      "/v1/worker/heartbeat": heartbeat,
      "/v1/worker/complete": (body) => { done.push(body); return {}; },
    });
    const worker = new Worker(client, { op: { 1: async (ctx) => {
      await new Promise((resolve) => ctx.signal.addEventListener("abort", resolve, { once: true }));
      return ctx.signal.reason;
    } } }, { heartbeatMs: 5, logger: quiet });
    await worker.handle({ workflow_id: "w", attempt_id: "a" });
    return done[0].output;
  };
  assert.equal(await make(() => ({ cancel_requested: true })), "cancel_requested");
  assert.equal(await make(() => { throw new TransportError("down"); }), "lease_lost");
});

test("a call is recorded when Loom comes back within the lease, and given up after it", async () => {
  const run = async (downMs, lease_ms) => {
    let back = 0;
    let calls = 0;
    let failed = 0;
    let aborted;
    const beats = [];
    const completed = [];
    const up = (reply) => (body) => {
      if (performance.now() < back) throw failed++ % 2 ? new TransportError("down") : new LoomError(503, "unavailable");
      return reply(body);
    };
    const client = new FakeClient([], {
      "/v1/worker/claim": up(() => ({ envelope: { operation: "op", operation_version: "1" }, lease_ms })),
      "/v1/worker/heartbeat": up((body) => { beats.push(body.sequence); return { lease_ms }; }),
      "/v1/worker/journal_begin": up(() => ({ state: "new", idempotency_key: "k" })),
      "/v1/worker/journal_commit": up(() => ({ state: "completed" })),
      "/v1/worker/complete": up((body) => { completed.push(body.output); return {}; }),
    });
    const handler = async (ctx) => {
      try {
        return await ctx.step("pay", "billable", () => {
          calls += 1;
          back = performance.now() + downMs;
          return { paid: true };
        });
      } finally {
        aborted = ctx.signal.aborted;
      }
    };
    const worker = new Worker(client, { op: { 1: handler } }, { heartbeatMs: 300, logger: quiet });
    const error = await worker.handle({ workflow_id: "w", attempt_id: "a" }).then(() => null, (e) => e);
    return { calls, aborted, beats, completed, error };
  };
  const recorded = await run(1000, 3000);
  assert.deepEqual([recorded.calls, recorded.aborted, recorded.completed, recorded.error], [1, false, [{ paid: true }], null]);
  assert.deepEqual(recorded.beats, [...new Set(recorded.beats)]);
  const began = performance.now();
  const late = await run(30000, 800);
  assert.ok(late.error && late.completed.length === 0);
  assert.ok(performance.now() - began < 3000);
});

test("handlers must be registered", () => {
  assert.throws(() => new Worker(new FakeClient(), {}), TypeError);
  assert.throws(() => new Worker(new FakeClient(), { op: { 1: "nope" } }), TypeError);
});

function fakeFetch(script) {
  const calls = [];
  const impl = async (url, init) => {
    calls.push({ url, ...init, body: init.body === undefined ? undefined : JSON.parse(init.body) });
    const step = script.shift();
    if (step instanceof Error) throw step;
    return new Response(step.body === undefined ? "" : JSON.stringify(step.body), { status: step.status ?? 200 });
  };
  return { impl, calls };
}

test("schedule commands read the revision and retry a stale one", async () => {
  const { impl, calls } = fakeFetch([{ body: { revision: 3 } }, { status: 409, body: { error: { code: "stale_revision" } } },
    { body: { revision: 4 } }, { body: { enabled: false } }]);
  const client = new Client({ url: "http://loom", token: "t", fetch: impl, retries: 0 });
  assert.deepEqual(await client.setSchedule("nightly", { command_id: "c1", enabled: false, reason: "pause" }), { enabled: false });
  assert.deepEqual(calls.at(-1).body, { command_id: "c1", enabled: false, reason: "pause", expected_revision: 4 });
  assert.equal(calls.at(-1).url, "http://loom/v1/schedules/nightly/set");
  await assert.rejects(client.createSchedule({ command_id: "c", schedule_id: "s", workflow: "w", version: "1", cron: "x", interval_ms: 1000 }), TypeError);
});

test("the client retries a lost reply with the same body, then gives up", async () => {
  const { impl, calls } = fakeFetch([new TypeError("reset"), { body: { workflow_id: "w1" } }]);
  const client = new Client({ url: "http://loom/", token: async () => "t", fetch: impl, retries: 2 });
  assert.deepEqual(await client.submit({ command_id: "c1" }), { workflow_id: "w1" });
  assert.equal(calls.length, 2);
  assert.deepEqual(calls[0].body, calls[1].body);
  assert.equal(calls[1].url, "http://loom/v1/runs");
  assert.equal(calls[1].headers.authorization, "Bearer t");

  const down = new Client({ url: "http://loom", token: "t", retries: 1, fetch: fakeFetch([new TypeError("a"), new TypeError("b")]).impl });
  await assert.rejects(down.getRun("x"), TransportError);
});

test("a signal or waitpoint is held until its step waits, 10 s unless told", async () => {
  const { impl, calls } = fakeFetch([{ body: { revision: 7 } }, { body: { accepted: true } },
    { body: { accepted: true } }, { body: { completed: true } }]);
  const client = new Client({ url: "http://loom", token: "t", fetch: impl, retries: 0 });
  await client.signal("r", { command_id: "s1", step_id: "a", signal_name: "go", value: 1 });
  assert.deepEqual(calls[1].body, { command_id: "s1", step_id: "a", signal_name: "go", value: 1, wait_ms: 10000, expected_revision: 7 });
  await client.signal("r", { command_id: "s2", step_id: "a", signal_name: "go", value: 1, expected_revision: 7, wait_ms: 0, wait_key: "second" });
  assert.equal(calls[2].body.wait_ms, 0);
  assert.equal(calls[2].body.wait_key, "second");
  await client.completeWaitpoint("tok", { ok: true }, { waitMs: 2500 });
  assert.deepEqual(calls[3].body, { value: { ok: true }, wait_ms: 2500 });
});

test("fork posts to the run's fork route", async () => {
  const { impl, calls } = fakeFetch([{ body: { workflow_id: "f", reused_steps: ["a"], rerun_steps: ["b"] } }]);
  const client = new Client({ url: "http://loom", token: "t", fetch: impl });
  assert.equal((await client.fork("r/1", { command_id: "f1", step_id: "b" })).workflow_id, "f");
  assert.equal(calls[0].url, "http://loom/v1/runs/r%2F1/fork");
  assert.deepEqual(calls[0].body, { command_id: "f1", step_id: "b" });
});

test("a request's value and response go through the client's codec", async () => {
  const codec = { encode: async (v) => ({ sealed: v }), decode: async (v) => (v && "sealed" in v ? v.sealed : v) };
  const { impl, calls } = fakeFetch([{ body: { response: { sealed: { answer: "HI" } } } }]);
  const client = new Client({ url: "http://loom", token: "t", fetch: impl, codec });
  assert.deepEqual(await client.sendRequest("r", { requestId: "q", stepId: "s", name: "n", value: { q: "hi" } }),
    { answer: "HI" });
  assert.deepEqual(calls[0].body.value, { sealed: { q: "hi" } });
});

test("the client reports Loom errors with their code and does not retry them", async () => {
  const { impl, calls } = fakeFetch([{ status: 409, body: { error: { code: "flow_limit_reached" } } }]);
  const client = new Client({ url: "http://loom", token: "t", fetch: impl });
  await assert.rejects(client.submitMany([{ command_id: "c" }]),
    (e) => e instanceof LoomError && e.status === 409 && e.code === "flow_limit_reached");
  assert.equal(calls.length, 1);
  assert.deepEqual(calls[0].body, { runs: [{ command_id: "c" }] });
});

test("the client builds run paths and queries", async () => {
  const { impl, calls } = fakeFetch([{ body: {} }, { body: {} }, { body: { response: { answer: 1 } } }]);
  const client = new Client({ url: "http://loom", token: "t", fetch: impl });
  await client.listRuns({ status: ["running", "held"], limit: 5, cursor: undefined });
  await client.cancel("a/b", { command_id: "c", expected_revision: 1, reason: "" });
  assert.deepEqual(await client.sendRequest("r", { requestId: "q", stepId: "s", name: "n", value: 1, timeoutMs: 100 }), { answer: 1 });
  assert.equal(calls[0].url, "http://loom/v1/runs?status=running&status=held&limit=5");
  assert.equal(calls[1].url, "http://loom/v1/runs/a%2Fb/cancel");
  assert.deepEqual(calls[2].body, { request_id: "q", step_id: "s", name: "n", value: 1, timeout_ms: 100 });
});

test("resolveStep posts the outcome, output and reason", async () => {
  const { impl, calls } = fakeFetch([{ body: { accepted: true } }]);
  const client = new Client({ url: "http://loom", token: "t", fetch: impl });
  await client.resolveStep("r/1", { command_id: "c", step_id: "hold", outcome: "completed", output: { ok: 1 }, reason: "lost" });
  assert.equal(calls[0].url, "http://loom/v1/runs/r%2F1/resolve-step");
  assert.deepEqual(calls[0].body, { command_id: "c", step_id: "hold", outcome: "completed", output: { ok: 1 }, reason: "lost" });
});

test("a step scores its run once; clients score and summarize", async () => {
  const fake = new FakeClient([{ state: "completed", result: { recorded: true } }]);
  assert.deepEqual(await new Context(fake, IDENTITY, {}).score("check", "quality", 0.8, { comment: "ok" }), { recorded: true });
  assert.deepEqual(fake.calls[0][1], { ...IDENTITY, key: "check", kind: "score", name: "quality", value: 0.8, comment: "ok" });
  const { impl, calls } = fakeFetch([{ body: { score_id: "e1" } }, { body: { scores: [] } }]);
  const client = new Client({ url: "http://loom", token: "t", fetch: impl });
  await client.scoreRun("r/1", { score_id: "e1", name: "quality", value: 0.2 });
  await client.scoreSummary({ name: "quality" });
  assert.equal(calls[0].url, "http://loom/v1/runs/r%2F1/scores");
  assert.equal(calls[1].url, "http://loom/v1/scores?name=quality");
});

test("setBreakpoints posts the breakpoints", async () => {
  const { impl, calls } = fakeFetch([{ body: { accepted: true } }]);
  const client = new Client({ url: "http://loom", token: "t", fetch: impl });
  await client.setBreakpoints("r/1", { command_id: "c", breakpoints: [{ step_id: "agent", key_prefix: "tool/refund/" }] });
  assert.equal(calls[0].url, "http://loom/v1/runs/r%2F1/breakpoints");
  assert.deepEqual(calls[0].body.breakpoints, [{ step_id: "agent", key_prefix: "tool/refund/" }]);
});

test("rescheduleTimer posts the new time and reason", async () => {
  const { impl, calls } = fakeFetch([{ body: { accepted: true, deadline_unix_ms: 5 } }]);
  const client = new Client({ url: "http://loom", token: "t", fetch: impl });
  const reply = await client.rescheduleTimer("r/1", { command_id: "c", step_id: "nap", delay_ms: 0, reason: "now" });
  assert.equal(reply.deadline_unix_ms, 5);
  assert.equal(calls[0].url, "http://loom/v1/runs/r%2F1/reschedule");
  assert.deepEqual(calls[0].body, { command_id: "c", step_id: "nap", delay_ms: 0, reason: "now" });
});

test("cancel and signal read the current revision when none is named", async () => {
  const { impl, calls } = fakeFetch([{ body: { revision: 4 } }, { body: {} }, { body: {} }]);
  const client = new Client({ url: "http://loom", token: "t", fetch: impl });
  await client.cancel("r1", { command_id: "c", reason: "why" });
  await client.signal("r1", { command_id: "s", step_id: "a", signal_name: "go", value: 1, expected_revision: 2 });
  assert.equal(calls[0].url, "http://loom/v1/runs/r1");
  assert.deepEqual(calls[1].body, { command_id: "c", reason: "why", expected_revision: 4 });
  assert.equal(calls[2].body.expected_revision, 2);
});

test("the client sends bulk selections, previews and result reads", async () => {
  const { impl, calls } = fakeFetch([{ body: {} }, { body: {} }, { body: {} }]);
  const client = new Client({ url: "http://loom", token: "t", fetch: impl });
  await client.bulkPreview({ operation: "pause", selection: { tag: "x" } });
  await client.bulkSelect({ command_id: "c", reason: "r", operation: "pause", selection: { tag: "x" }, limit: 5 });
  await client.bulkResult("a/b");
  assert.deepEqual(calls.map((c) => c.url), [
    "http://loom/v1/bulk/preview", "http://loom/v1/bulk/select", "http://loom/v1/bulk-commands/a%2Fb"]);
  assert.deepEqual(calls[1].body, { command_id: "c", reason: "r", operation: "pause", selection: { tag: "x" }, limit: 5 });
});

test("a completed result the output schema refused rejects as a StepError", async () => {
  const refused = { reason: "output_schema_mismatch", path: ["answer"], error: "type: \"string\"", output: { answer: 1 } };
  const client = new FakeClient([{ state: "new" }, { state: "failed", result: refused }]);
  const ctx = new Context(client, IDENTITY, {});
  const schema = { type: "object", required: ["answer"] };
  await assert.rejects(ctx.step("ask", "read_only", () => ({ answer: 1 }), { outputSchema: schema }),
    (e) => e instanceof StepError && e.result.reason === "output_schema_mismatch");
  assert.deepEqual(client.calls[0][1].output_schema, schema);
});

test("a call with a retry policy runs again after it throws, until Loom says no", async () => {
  const client = new FakeClient([
    { state: "new" }, { state: "retry", retry_after_ms: 1 },
    { state: "new" }, { state: "retry", retry_after_ms: 1 },
    { state: "new" }, { state: "failed", result: { reason: "retries_exhausted", tries: 3, error: { type: "Error", message: "down" } } },
  ]);
  const ctx = new Context(client, IDENTITY, {});
  let runs = 0;
  await assert.rejects(ctx.step("send", "read_only", () => { runs++; throw new Error("down"); },
    { retry: { maxAttempts: 3, initialDelayMs: 1 }, waitMs: 500 }),
  (e) => e instanceof StepError && e.result.reason === "retries_exhausted");
  assert.equal(runs, 3);
  assert.deepEqual(client.calls[0][1].retry, { max_attempts: 3, initial_delay_ms: 1 });
  assert.equal(client.calls[0][1].wait_ms, 500);
  assert.deepEqual(client.calls[1][1], { ...IDENTITY, key: "send", outcome: "retry", result: { type: "Error", message: "down" } });
});

test("a failed call reports how long the provider asked to wait", async () => {
  const error = (fields) => Object.assign(new Error("429"), fields);
  const date = new Date(Date.now() + 60_000).toUTCString();
  for (const [thrown, expected] of [
    [new Failed({ reason: "rate_limited" }, { retryAfterMs: 1500 }), 1500],
    [new Failed({}, { retryAfterMs: 1e12 }), 86_400_000],
    [error({ responseHeaders: { "retry-after": "30" } }), 30_000],
    [error({ headers: new Headers({ "Retry-After": "2" }) }), 2000],
    [error({ response: { headers: { "Retry-After": "30", "Retry-After-Ms": "1200" } } }), 1200],
    [error({ headers: { "retry-after": date } }), (ms) => ms > 55_000 && ms <= 60_000],
    // Nothing usable: the policy's own backoff applies.
    [error({ headers: { "retry-after": "soon" } }), undefined],
    [error({ headers: { "retry-after": "-1" } }), undefined],
    [error({ headers: {} }), undefined],
    [Object.defineProperty(new Error("429"), "headers", { get() { throw new Error("gone"); } }), undefined],
    [new Error("down"), undefined],
  ]) {
    const client = new FakeClient([{ state: "new" }, { state: "yield" }]);
    await assert.rejects(new Context(client, IDENTITY, {}).step("model", "billable", () => { throw thrown; },
      { retry: { maxAttempts: 2 } }), isYield);
    const sent = client.calls[1][1].retry_after_ms;
    if (typeof expected === "function") assert.ok(expected(sent), String(sent));
    else assert.equal(sent, expected);
  }
});

test("a retried call that then succeeds is committed; a long backoff yields", async () => {
  const ok = new FakeClient([{ state: "new" }, { state: "retry", retry_after_ms: 1 }, { state: "retry", retry_after_ms: 1 },
    { state: "new" }, { state: "completed" }]);
  let runs = 0;
  const ctx = new Context(ok, IDENTITY, {});
  assert.equal(await ctx.step("send", "read_only", () => { if (runs++ === 0) throw new Error("x"); return 7; },
    { retry: { maxAttempts: 2 } }), 7);
  assert.equal(ok.calls.at(-1)[1].outcome, "completed");

  const slow = new Context(new FakeClient([{ state: "new" }, { state: "yield" }]), IDENTITY, {});
  await assert.rejects(slow.step("send", "read_only", () => { throw new Error("x"); }, { retry: { maxAttempts: 2 } }),
    (e) => isYield(e));
  // Without a policy an error propagates as before.
  const plain = new Context(new FakeClient([{ state: "new" }]), IDENTITY, {});
  await assert.rejects(plain.step("send", "read_only", () => { throw new Error("boom"); }), /boom/);
});

test("patched asks for a patch marker and returns its recorded answer", async () => {
  const client = new FakeClient([{ state: "completed", result: true }, { state: "completed", result: false }]);
  const ctx = new Context(client, IDENTITY, {});
  assert.equal(await ctx.patched("dedupe"), true);
  assert.equal(await ctx.patched("other"), false);
  assert.deepEqual(client.calls[0][1], { ...IDENTITY, key: "patch:dedupe", kind: "patch" });
});

test("map runs items as journaled calls, concurrently, results in order", async () => {
  let running = 0;
  let peak = 0;
  const client = new FakeClient([], {
    "/v1/worker/journal_begin": (body) => (body.key === "double/1"
      ? { state: "completed", result: "recorded" } : { state: "new", idempotency_key: `k-${body.key}` }),
    "/v1/worker/journal_commit": () => ({ state: "completed" }),
  });
  const ctx = new Context(client, IDENTITY, {});
  const double = async (n) => {
    running += 1; peak = Math.max(peak, running);
    await new Promise((r) => setTimeout(r, 20));
    running -= 1;
    return n * 2;
  };
  assert.deepEqual(await ctx.map("double", [1, 2, 3, 4, 5], double, { concurrency: 2 }), [2, "recorded", 6, 8, 10]);
  assert.equal(peak, 2);
  const begins = client.calls.filter(([p]) => p.endsWith("journal_begin")).map(([, b]) => b);
  assert.equal(begins.find((b) => b.key === "double/3").input, 4);
  assert.deepEqual(await ctx.map("keyed", ["a"], (item, { idempotencyKey }) => `${item}:${idempotencyKey}`), ["a:k-keyed/0"]);
  assert.deepEqual(await ctx.parallel({ x: () => 1, y: () => 2 }), { x: 1, y: 2 });
});

test("map rejects with the first failure after the rest finish; fanOut joins children", async () => {
  const client = new FakeClient([], {
    "/v1/worker/journal_begin": () => ({ state: "new", idempotency_key: "k" }),
    "/v1/worker/journal_commit": () => ({ state: "completed" }),
  });
  const ctx = new Context(client, IDENTITY, {});
  const finished = [];
  await assert.rejects(ctx.map("w", [0, 1, 2, 3], async (n) => {
    if (n === 1 || n === 3) throw new StepFailure({ bad: n });
    await new Promise((r) => setTimeout(r, 10));
    finished.push(n);
    return n;
  }, { concurrency: 4 }), (e) => e instanceof StepError && e.result.bad === 1);
  assert.deepEqual(finished.sort(), [0, 2]);

  const kids = new FakeClient([{ state: "completed", result: { workflow_id: "c0" } }, { state: "completed", result: { workflow_id: "c1" } },
    { state: "completed", result: { "f/0": { status: "completed", output: 1 }, "f/1": { status: "completed", output: 2 } } }]);
  const parent = new Context(kids, IDENTITY, {});
  assert.deepEqual((await parent.fanOut("f", "leaf", [{ n: 1 }, { n: 2 }])).map((r) => r.output), [1, 2]);
  assert.deepEqual(kids.calls[2][1].keys, ["f/0", "f/1"]);
});

test("map settles or stops early when asked", async () => {
  const client = new FakeClient([], {
    "/v1/worker/journal_begin": () => ({ state: "new", idempotency_key: "k" }),
    "/v1/worker/journal_commit": () => ({ state: "completed" }),
  });
  const ctx = new Context(client, IDENTITY, {});
  const work = (n) => { if (n === 1) throw new StepFailure({ bad: n }); return n * 10; };
  assert.deepEqual(await ctx.map("s", [0, 1, 2], work, { settle: true }),
    [{ ok: true, value: 0 }, { ok: false, error: { bad: 1 } }, { ok: true, value: 20 }]);
  const started = [];
  const tracked = (n) => { started.push(n); return work(n); };
  assert.deepEqual(await ctx.map("f", [0, 1, 2, 3], tracked, { concurrency: 1, settle: true, failFast: true }),
    [{ ok: true, value: 0 }, { ok: false, error: { bad: 1 } }, { ok: false, skipped: true }, { ok: false, skipped: true }]);
  assert.deepEqual(started, [0, 1]);
  await assert.rejects(ctx.map("z", [0], () => { throw new TypeError("bug"); }, { settle: true }), TypeError);
});

test("wait sends its signal schema when given one", async () => {
  const client = new FakeClient([{ state: "completed", result: { ok: true } }, { state: "completed", result: 1 }]);
  const ctx = new Context(client, IDENTITY, {});
  assert.deepEqual(await ctx.wait("approval", "approved", 1000, { schema: { type: "object" } }), { signalled: true, value: { ok: true } });
  assert.deepEqual(client.calls[0][1], { ...IDENTITY, key: "approval", kind: "wait", signal_name: "approved", timeout_ms: 1000,
    signal_schema: { type: "object" } });
  await ctx.wait("plain", "go", 1000);
  assert.ok(!("signal_schema" in client.calls[1][1]));
});

test("ask sends the question and schema and returns the answer or a timeout", async () => {
  const client = new FakeClient([{ state: "completed", result: { ok: true }, wait_outcome: "signalled" },
    { state: "completed", result: null, wait_outcome: "timed_out" }]);
  const ctx = new Context(client, IDENTITY, {});
  const schema = { type: "object" };
  assert.deepEqual(await ctx.ask("refund", { amount: 5 }, { answerSchema: schema, timeoutMs: 1000 }),
    { answered: true, answer: { ok: true } });
  assert.deepEqual(client.calls[0][1],
    { ...IDENTITY, key: "refund", kind: "ask", question: { amount: 5 }, timeout_ms: 1000, answer_schema: schema });
  assert.deepEqual(await ctx.ask("note", "Anything?"), { answered: false, answer: null });
  assert.equal(client.calls[1][1].timeout_ms, 604800000);
  assert.ok(!("answer_schema" in client.calls[1][1]));
});

test("answer posts to the run's answers", async () => {
  const { impl, calls } = fakeFetch([{ body: { accepted: true } }]);
  const client = new Client({ url: "http://loom", token: "t", fetch: impl });
  await client.answer("r/1", { command_id: "c", step_id: "agent", answer: { ok: true } });
  assert.equal(calls[0].url, "http://loom/v1/runs/r%2F1/answers");
  assert.deepEqual(calls[0].body, { command_id: "c", step_id: "agent", answer: { ok: true } });
});

test("Yield is an Error so stack traces work, but isYield tells it apart", () => {
  const y = new Yield("k");
  assert.ok(y instanceof Error && isYield(y) && !isYield(new Error("x")));
});

test("a step function receives the entry's idempotency key", async () => {
  const ctx = new Context(new FakeClient([{ state: "new", idempotency_key: "loom_abc" }, { state: "completed" }]), IDENTITY, {});
  let seen;
  await ctx.step("charge", "idempotent_mutation", ({ idempotencyKey }) => { seen = idempotencyKey; return 1; });
  assert.equal(seen, "loom_abc");
});

test("an entry left open by a lost attempt is settled by the reconcile check", async () => {
  const unknown = { state: "unknown", idempotency_key: "loom_k" };
  const found = new FakeClient([unknown, { state: "completed" }]);
  assert.deepEqual(await new Context(found, IDENTITY, {}).step("send", "uncertain_mutation", () => assert.fail("re-sent"),
    { reconcile: ({ idempotencyKey }) => ({ completed: { id: idempotencyKey } }) }), { id: "loom_k" });
  assert.deepEqual(found.calls[1][1], { ...IDENTITY, key: "send", outcome: "completed", result: { id: "loom_k" } });

  const fresh = new FakeClient([unknown, { state: "completed" }]);
  assert.equal(await new Context(fresh, IDENTITY, {}).step("send", "uncertain_mutation", () => 7,
    { reconcile: () => ({ notStarted: true }) }), 7);

  const failed = new FakeClient([unknown, { state: "failed" }]);
  await assert.rejects(new Context(failed, IDENTITY, {}).step("send", "uncertain_mutation", () => 1,
    { reconcile: () => ({ failed: { bounced: true } }) }), StepError);

  for (const reconcile of [undefined, () => null]) {
    await assert.rejects(new Context(new FakeClient([unknown]), IDENTITY, {}).step("send", "uncertain_mutation", () => 1,
      { reconcile }), UnresolvedEffect);
  }
});

test("by default an effect nothing settles is recorded uncertain and raised, never rerun", async () => {
  const unknown = { state: "unknown", idempotency_key: "loom_k", on_unresolved: "surface" };
  const client = new FakeClient([unknown, { state: "uncertain" }]);
  let ran = false;
  const error = await new Context(client, IDENTITY, {}).step("send", "uncertain_mutation", () => { ran = true; }, {
    reconcile: () => null,
  }).catch((e) => e);
  assert.ok(error instanceof EffectUncertain && error instanceof StepError);
  assert.equal(ran, false);
  assert.deepEqual([error.key, error.idempotencyKey, error.result], ["send", "loom_k",
    { reason: "outcome_unknown", idempotency_key: "loom_k" }]);
  assert.deepEqual(client.calls[1], ["/v1/worker/journal_commit", { ...IDENTITY, key: "send", outcome: "uncertain",
    result: { reason: "outcome_unknown", idempotency_key: "loom_k" } }]);

  // Later attempts get the recorded uncertainty back.
  const later = new Context(new FakeClient([{ state: "uncertain", result: error.result }]), IDENTITY, {});
  await assert.rejects(later.step("send", "uncertain_mutation", () => assert.fail("ran")), EffectUncertain);

  // Unhandled, it is a definite failure that another attempt would not change.
  const completion = await runHandler((c) => c.step("send", "uncertain_mutation", () => 1),
    new Context(new FakeClient([{ state: "uncertain", result: error.result }]), IDENTITY, {}), quiet);
  assert.deepEqual([completion.outcome, completion.retryable, completion.output],
    ["failed", false, { reason: "outcome_unknown", idempotency_key: "loom_k", key: "send" }]);
});

test("an unresolved effect ends the attempt uncertain with reason unresolved_effect", async () => {
  const ctx = new Context(new FakeClient([{ state: "unknown" }]), IDENTITY, {});
  const completion = await runHandler((c) => c.step("send", "uncertain_mutation", () => 1), ctx, quiet);
  assert.deepEqual([completion.outcome, completion.output], ["uncertain", { reason: "unresolved_effect", key: "send" }]);
});

test("waitForEvent records an event wait and returns the matching event", async () => {
  const pending = new FakeClient([{ state: "yield" }]);
  await assert.rejects(new Context(pending, IDENTITY, {}).waitForEvent("paid", "payment.completed",
    { match: [{ path: ["order"], equals: "A-1" }, { path: ["test"], notEquals: true }], timeoutMs: 1000 }), isYield);
  assert.deepEqual(pending.calls[0][1], { ...IDENTITY, key: "paid", kind: "event", event_type: "payment.completed",
    filter: [{ path: ["order"], equals: "A-1" }, { path: ["test"], not_equals: true }], timeout_ms: 1000 });
  const event = { id: "e3", type: "payment.completed", payload: { order: "A-1" } };
  const done = new Context(new FakeClient([{ state: "completed", result: event, wait_outcome: "signalled" }]), IDENTITY, {});
  assert.deepEqual(await done.waitForEvent("paid", "payment.completed", { timeoutMs: 1000 }), { received: true, event });
  const timed = new Context(new FakeClient([{ state: "completed", result: null, wait_outcome: "timed_out" }]), IDENTITY, {});
  assert.deepEqual(await timed.waitForEvent("paid", "payment.completed", { timeoutMs: 1000 }), { received: false, event: null });
});

test("continueAsNew starts the successor and completes the step with continued_as", async () => {
  const client = new FakeClient([{ state: "completed", result: { workflow_id: "wf-next" } }]);
  const ctx = new Context(client, IDENTITY, {});
  const completion = await runHandler(async (c) => { await c.continueAsNew({ turn: 2 }); return "unreachable"; }, ctx, quiet);
  assert.deepEqual([completion.outcome, completion.output], ["completed", { continued_as: "wf-next" }]);
  assert.deepEqual(client.calls[0][1], { ...IDENTITY, key: "loom:continue", kind: "continue", input: { turn: 2 } });
  await assert.rejects(new Context(new FakeClient([{ state: "failed", result: { reason: "forbidden" } }]), IDENTITY, {})
    .continueAsNew({}), StepError);
  assert.ok(new ContinueAsNew("x") instanceof Error);
});

test("a replayed step that continued as a new run completes with continued_as", async () => {
  const checks = [];
  const recorded = {
    async get() {
      return { envelope: { workflow_id: "w", attempt_id: "a", input: {} }, step_status: "completed" };
    },
    async post(path, body) {
      checks.push(body);
      if (body.done) return { status: "ok", divergences: [] };
      return { state: "completed", result: { workflow_id: "wf-next" } };
    },
  };
  const report = await replay(recorded, "w", "s", async (c) => { await c.continueAsNew({ turn: 2 }); return "unreachable"; });
  assert.deepEqual([report.status, report.completed, report.result], ["ok", true, { continued_as: "wf-next" }]);
  assert.deepEqual(report.requested, ["loom:continue"]);
  assert.deepEqual(checks.at(-1), { requested: ["loom:continue"], done: true });
});

test("sleepUntil records the absolute time and log writes to the log channel", async () => {
  const client = new FakeClient([{ state: "yield" }]);
  await assert.rejects(new Context(client, IDENTITY, {}).sleepUntil("nap", new Date(5000)), isYield);
  assert.deepEqual(client.calls[0][1], { ...IDENTITY, key: "nap", kind: "sleep", until_unix_ms: 5000 });
  const logs = new FakeClient([{ sequence: 7 }]);
  assert.equal(await new Context(logs, IDENTITY, {}).log("info", "planned", { steps: 3 }), 7);
  const [path, body] = logs.calls[0];
  assert.deepEqual([path, body.channel, body.data.level, body.data.message, body.data.fields], ["/v1/worker/stream_emit", "log", "info", "planned", { steps: 3 }]);
});

test("schedule exposes the slot a scheduled run serves", () => {
  const slot = { schedule_id: "daily", occurrence_id: "occ-1", kind: "backfill", scheduled_for_unix_ms: 5 };
  assert.deepEqual(new Context(new FakeClient([]), IDENTITY, { schedule: slot }).schedule, slot);
  assert.equal(new Context(new FakeClient([]), IDENTITY, {}).schedule, null);
});

test("step sends a cache request and returns a cached result without running", async () => {
  const client = new FakeClient([{ state: "completed", result: { answer: 42 }, cached: true }]);
  let ran = false;
  const result = await new Context(client, IDENTITY, {}).step("model", "billable", () => { ran = true; }, {
    input: { prompt: "hi" }, cache: { ttlMs: 60_000, name: "answers" },
  });
  assert.deepEqual([result, ran], [{ answer: 42 }, false]);
  assert.deepEqual(client.calls[0][1].cache, { ttl_ms: 60_000, name: "answers" });
});

test("rateLimit waits in the worker for a short retry, yields for a long one and settles", async () => {
  const client = new FakeClient([
    { state: "retry", retry_after_ms: 5 },
    { state: "completed", result: { units: 3, remaining: 7 } },
    { state: "yield" },
  ]);
  const ctx = new Context(client, IDENTITY, {});
  assert.deepEqual(await ctx.rateLimit("tokens", "tpm", { units: 3, limitKey: "u1", waitMs: 1000 }), { units: 3, remaining: 7 });
  const [first, second] = client.calls.map(([, body]) => body);
  assert.deepEqual({ ...first, wait_ms: 0 }, { ...IDENTITY, key: "tokens", kind: "rate_limit", limiter: "tpm", units: 3, limit_key: "u1", wait_ms: 0 });
  assert.ok(second.wait_ms <= first.wait_ms);
  await assert.rejects(ctx.rateLimit("more", "tpm", { waitMs: 0 }), isYield);
  assert.equal(ctx.yielded, "more");
  const settle = new FakeClient([{ state: "completed", result: { delta: -2 } }]);
  assert.deepEqual(await new Context(settle, IDENTITY, {}).settleRateLimit("tokens", 1), { delta: -2 });
  assert.deepEqual(settle.calls[0][1], { ...IDENTITY, key: "tokens:settle", kind: "rate_limit_settle", acquired_key: "tokens", units: 1 });
});

test("listMemory and a put with a ttl send their fields", async () => {
  const client = new FakeClient([
    { state: "completed", result: { entries: [{ key: "u1/a", value: 1 }], next: null } },
    { state: "completed", result: { written: true, revision: 3 } },
  ]);
  const ctx = new Context(client, IDENTITY, {});
  assert.deepEqual(await ctx.listMemory("page", "notes", { prefix: "u1/" }), { entries: [{ key: "u1/a", value: 1 }], next: null });
  assert.deepEqual(client.calls[0][1], { ...IDENTITY, key: "page", kind: "memory_list", store: "notes", prefix: "u1/", after: "", limit: 20 });
  await ctx.putMemory("save", "session", "s1", { turns: 1 }, { ttlMs: 60_000 });
  assert.equal(client.calls[1][1].ttl_ms, 60_000);
});

test("updateMemory reads again when another writer got there first", async () => {
  const client = new FakeClient([
    { state: "completed", result: { value: { visits: 1 }, revision: 4 } },
    { state: "completed", result: { written: false, revision: 7 } },
    { state: "completed", result: { value: { visits: 5 }, revision: 7 } },
    { state: "completed", result: { written: true, revision: 8 } },
  ]);
  const ctx = new Context(client, IDENTITY, {});
  const seen = [];
  const done = await ctx.updateMemory("visit", "profiles", "u1", (v) => { seen.push(v); return { visits: (v?.visits ?? 0) + 1 }; });
  assert.deepEqual(done, { value: { visits: 6 }, revision: 8 });
  assert.deepEqual(seen, [{ visits: 1 }, { visits: 5 }]);
  assert.deepEqual(client.calls.map((c) => c[1].key), ["visit:get:0", "visit:put:0", "visit:get:1", "visit:put:1"]);
  assert.deepEqual(client.calls[1][1], { ...IDENTITY, key: "visit:put:0", kind: "memory_put", store: "profiles",
    memory_key: "u1", value: { visits: 2 }, expected_revision: 4 });
  assert.deepEqual(client.calls[0][1], { ...IDENTITY, key: "visit:get:0", kind: "memory_get", store: "profiles", memory_key: "u1" });
});

test("a step guarded by a circuit breaker waits for a short retry and yields for a long one", async () => {
  const client = new FakeClient([
    { state: "retry", retry_after_ms: 5 },
    { state: "new", idempotency_key: "k" },
    {},
    { state: "yield" },
  ]);
  const ctx = new Context(client, IDENTITY, {});
  let ran = 0;
  const call = () => { ran += 1; return { answer: 42 }; };
  assert.deepEqual(await ctx.step("model", "billable", call, { input: { p: 1 }, circuitBreaker: "openai", waitMs: 1000 }), { answer: 42 });
  const [first, second, commit] = client.calls.map(([, body]) => body);
  assert.equal(first.circuit_breaker, "openai");
  assert.ok(first.wait_ms <= 1000 && second.wait_ms <= first.wait_ms);
  assert.equal(commit.outcome, "completed");
  await assert.rejects(ctx.step("other", "billable", call, { circuitBreaker: "openai", waitMs: 0 }), isYield);
  assert.equal(ctx.yielded, "other");
  assert.equal(ran, 1);
});

test("a step sends its saga undo with the call", async () => {
  const client = new FakeClient([{ state: "new", idempotency_key: "k" }, {}]);
  const ctx = new Context(client, IDENTITY, {});
  await ctx.step("charge", "idempotent_mutation", () => ({ charge_id: "ch_1" }), {
    compensate: { operation: "payments.refund", version: "1", input: { amount: 5 } },
  });
  assert.deepEqual(client.calls[0][1].compensate, { operation: "payments.refund", operation_version: "1", input: { amount: 5 } });
});

test("receive returns a queued message, null when none, and yields to wait", async () => {
  const message = { message_id: "a", sequence: 1, value: "hi", sent_at_unix_ms: 5 };
  const client = new FakeClient([{ state: "completed", result: message }, { state: "completed", result: null }, { state: "yield" }]);
  const ctx = new Context(client, IDENTITY, {});
  assert.deepEqual(await ctx.receive("m1", { timeoutMs: 1000 }), message);
  assert.equal(await ctx.receive("m2", { timeoutMs: 0 }), null);
  await assert.rejects(ctx.receive("m3", { timeoutMs: 1000 }));
  assert.equal(ctx.yielded, "m3");
  assert.deepEqual(client.calls[0][1], { ...IDENTITY, key: "m1", kind: "receive", timeout_ms: 1000 });
});

test("createWaitpoint returns the token and its completion URL", async () => {
  const client = new FakeClient([{ state: "completed", result: { token: "wp_abc" } }]);
  client.url = "http://loom.test";
  const wp = await new Context(client, IDENTITY, {}).createWaitpoint("link", "approved");
  assert.deepEqual(wp, { token: "wp_abc", url: "http://loom.test/v1/waitpoints/wp_abc" });
  assert.deepEqual(client.calls[0][1], { ...IDENTITY, key: "link", kind: "token", signal_name: "approved" });
});

test("lifecycle hooks wrap the handler and see each attempt's outcome", async () => {
  const seen = [];
  const hooks = {
    middleware: [async (_ctx, next) => { seen.push("outer"); const v = await next(); seen.push("outer done"); return v; }],
    onStart: () => seen.push("start"),
    onSuccess: (_ctx, output) => seen.push(`success ${output}`),
    onFailure: (_ctx, completion) => seen.push(`failure ${completion.outcome}`),
    onWait: (_ctx, completion) => seen.push(`wait ${completion.receipt_ref}`),
    onComplete: () => { seen.push("complete"); throw new Error("ignored"); },
  };
  const quiet = { warn: () => seen.push("warned"), error: () => {} };
  const ctx = () => new Context(new FakeClient([{ state: "yield" }]), IDENTITY, {});

  assert.equal((await runHandler(() => 7, ctx(), quiet, hooks)).outcome, "completed");
  assert.deepEqual(seen.splice(0), ["outer", "start", "outer done", "success 7", "complete", "warned"]);

  await runHandler((c) => c.sleep("nap", 10), ctx(), quiet, hooks);
  assert.deepEqual(seen.splice(0), ["outer", "start", "wait loom:yield:nap", "complete", "warned"]);

  const failing = { ...hooks, onStart: () => { throw new Error("no database"); } };
  assert.equal((await runHandler(() => 7, ctx(), quiet, failing)).outcome, "uncertain");
  assert.deepEqual(seen.splice(0), ["outer", "failure uncertain", "complete", "warned"]);
});

test("setMetadata posts one set update and returns the run's metadata", async () => {
  const client = new FakeClient([{ metadata: { phase: "indexing" } }]);
  assert.deepEqual(await new Context(client, IDENTITY, {}).setMetadata("phase", "indexing"), { phase: "indexing" });
  assert.deepEqual(client.calls[0], ["/v1/worker/metadata", { ...IDENTITY, updates: [{ op: "set", key: "phase", value: "indexing" }] }]);
});

test("an encrypting codec keeps payloads from Loom and replays them decrypted", async () => {
  const { aesGcmCodec, isEncrypted } = await import("../src/codec.js");
  const { contextFor } = await import("../src/worker.js");
  const key = new Uint8Array(32).map((_, i) => i);
  const codec = aesGcmCodec({ keys: { k1: key }, current: "k1" });
  // The vector the Python and Go SDKs check too.
  assert.deepEqual(await codec.encode({ a: 1, s: "héllo" }), { "loom:encrypted": { v: 1, alg: "A256GCM", kid: "k1",
    iv: "SOA3gpswRfuVYk5L", data: "Ra9Ddbdc0SoDDzU_D5XUtfi2NcnPNV-pC3PysRfzAcexSKKb" } });

  const secret = await codec.encode({ ssn: "123" });
  const first = new FakeClient([{ state: "new" }, {}]);
  const ctx = await contextFor(first, IDENTITY, { input: { workflow: secret } }, codec);
  assert.deepEqual(ctx.workflowInput, { ssn: "123" });
  assert.deepEqual(await ctx.step("look", "read_only", () => ({ found: true }), { input: { q: "x" } }), { found: true });
  const [[, begin], [, commit]] = first.calls;
  assert.ok(isEncrypted(begin.input) && isEncrypted(commit.result));
  // Deterministic, so a later attempt's input matches the recorded one.
  assert.deepEqual(begin.input, await codec.encode({ q: "x" }));

  const again = await contextFor(new FakeClient([{ state: "completed", result: commit.result }]), IDENTITY, {}, codec);
  assert.deepEqual(await again.step("look", "read_only", () => assert.fail("ran again"), { input: { q: "x" } }), { found: true });

  const done = await runHandler(() => ({ answer: 42 }), await contextFor(new FakeClient([]), IDENTITY, {}, codec), quiet);
  assert.deepEqual(await codec.decode(done.output), { answer: 42 });
  const lost = await runHandler(() => { throw new Error("x"); }, await contextFor(new FakeClient([]), IDENTITY, {}, codec), quiet);
  assert.deepEqual(lost.output, { reason: "executor_failed" });

  const other = aesGcmCodec({ keys: { k2: new Uint8Array(32) }, current: "k2" });
  await assert.rejects(other.decode(secret), /no key for kid k1/);
});

test("the worker renews at least three times per granted lease", async () => {
  const { renewEvery } = await import("../src/worker.js");
  assert.equal(renewEvery(10000, 30000), 10000);
  assert.equal(renewEvery(10000, 3000), 1000);
  assert.equal(renewEvery(10000, undefined), 10000);
  assert.equal(renewEvery(5000, 600000), 5000);
});

test("waitForEvent sends every operator in wire form and needs exactly one per condition", async () => {
  const client = new FakeClient([{ state: "yield" }]);
  await assert.rejects(new Context(client, IDENTITY, {}).waitForEvent("big", "order.paid", {
    match: [{ path: ["total"], gte: 500 }, { path: ["region"], in: ["eu"] }, { path: ["sku"], startsWith: "PRO-" },
      { path: ["coupon"], exists: false }, { path: ["state"], notIn: ["void"] }],
    timeoutMs: 1000,
  }), isYield);
  assert.deepEqual(client.calls[0][1].filter, [{ path: ["total"], gte: 500 }, { path: ["region"], in: ["eu"] },
    { path: ["sku"], starts_with: "PRO-" }, { path: ["coupon"], exists: false }, { path: ["state"], not_in: ["void"] }]);
  await assert.rejects(new Context(new FakeClient([]), IDENTITY, {}).waitForEvent("x", "t", {
    match: [{ path: ["a"], gt: 1, lt: 2 }], timeoutMs: 1000,
  }), TypeError);
});

test("waitAny sends named branches and returns the one that came, or the timeout", async () => {
  const client = new FakeClient([
    { state: "completed", result: { name: "approved", value: { by: "ana" } }, wait_outcome: "signalled" },
    { state: "completed", result: { name: "timeout", value: null }, wait_outcome: "timed_out" },
  ]);
  const ctx = new Context(client, IDENTITY, {});
  const branches = {
    reply: { message: true },
    approved: { signal: "approved", schema: { type: "object" } },
    paid: { event: "order.paid", match: [{ path: ["order"], equals: "o1" }, { path: ["sku"], startsWith: "P" }] },
  };
  assert.deepEqual(await ctx.waitAny("turn", branches, { timeoutMs: 1000 }), { name: "approved", value: { by: "ana" } });
  assert.deepEqual(client.calls[0][1], { ...IDENTITY, key: "turn", kind: "wait_any", timeout_ms: 1000, branches: [
    { name: "reply", message: true },
    { name: "approved", signal: "approved", schema: { type: "object" } },
    { name: "paid", event: "order.paid", filter: [{ path: ["order"], equals: "o1" }, { path: ["sku"], starts_with: "P" }] },
  ] });
  assert.deepEqual(await ctx.waitAny("again", branches, { timeoutMs: 10 }), { name: "timeout", value: null });
});

test("waitForEvent sends anyOf and allOf groups in wire form, mapping their members", async () => {
  const client = new FakeClient([{ state: "yield" }]);
  await assert.rejects(new Context(client, IDENTITY, {}).waitForEvent("g", "order.paid", {
    match: [{ anyOf: [{ path: ["tier"], equals: "gold" }, { allOf: [{ path: ["total"], gte: 500 }, { path: ["sku"], startsWith: "PRO-" }] }] }],
    timeoutMs: 1000,
  }), isYield);
  assert.deepEqual(client.calls[0][1].filter, [{ any_of: [{ path: ["tier"], equals: "gold" },
    { all_of: [{ path: ["total"], gte: 500 }, { path: ["sku"], starts_with: "PRO-" }] }] }]);
  await assert.rejects(new Context(new FakeClient([]), IDENTITY, {}).waitForEvent("x", "t", {
    match: [{ anyOf: { path: ["a"], equals: 1 } }], timeoutMs: 1000,
  }), TypeError);
});

test("the codec server decodes values for the dashboard's origin only", async () => {
  const { aesGcmCodec } = await import("../src/codec.js");
  const { createCodecServer } = await import("../src/index.js");
  const codec = aesGcmCodec({ keys: { k1: new Uint8Array(32).map((_, i) => i) }, current: "k1" });
  const sealed = { "loom:encrypted": { v: 1, alg: "A256GCM", kid: "k1", iv: "SOA3gpswRfuVYk5L",
    data: "Ra9Ddbdc0SoDDzU_D5XUtfi2NcnPNV-pC3PysRfzAcexSKKb" } };
  const origin = "https://loom.example.com";
  let signedIn = true;
  const handle = createCodecServer({ codec, allowOrigin: origin, authorize: async () => signedIn });
  const post = (body, headers = { origin }, path = "/codec/decode") =>
    handle(new Request(`https://codec.example.com${path}`, { method: "POST", headers, body: JSON.stringify(body) }));

  const ok = await post({ values: [sealed, "plain"] });
  assert.equal(ok.status, 200);
  assert.equal(ok.headers.get("access-control-allow-origin"), origin);
  assert.equal(ok.headers.get("access-control-allow-credentials"), "true");
  assert.deepEqual(await ok.json(), { values: [{ a: 1, s: "héllo" }, "plain"] });

  const preflight = await handle(new Request("https://codec.example.com/codec/decode", { method: "OPTIONS", headers: { origin } }));
  assert.equal(preflight.status, 204);
  assert.equal(preflight.headers.get("access-control-allow-methods"), "POST");
  const foreign = { origin: "https://evil.example" };
  assert.equal((await handle(new Request("https://codec.example.com/codec/decode", { method: "OPTIONS", headers: foreign }))).status, 403);
  assert.equal((await post({ values: [sealed] }, foreign)).status, 403);
  assert.equal((await post({ values: [] })).status, 400);
  assert.equal((await post({ values: [sealed] }, { origin }, "/codec/encode")).status, 404);
  const tampered = { "loom:encrypted": { ...sealed["loom:encrypted"], data: "Sa9Ddbdc0SoDDzU_D5XUtfi2NcnPNV-pC3PysRfzAcexSKKb" } };
  assert.deepEqual(await (await post({ values: [tampered] })).json(), { error: "decode_failed" });
  signedIn = false;
  assert.equal((await post({ values: [sealed] })).status, 401);
  assert.throws(() => createCodecServer({ codec }), TypeError);
});
