// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// The push handler without a server: signatures, routing and completions.
import { test } from "node:test";
import assert from "node:assert/strict";
import { createHmac } from "node:crypto";
import { Failed, createPushHandler, toLambdaHandler } from "../src/index.js";

const SECRET = "loom-push-test-secret-0123456789";
const quiet = { error() {} };

function invocation(envelope = {}) {
  return {
    schema_version: 1,
    endpoint: "fn",
    identity: { workflow_id: "w", attempt_id: "a", claim_id: "push-a" },
    envelope: { operation: "op", operation_version: "1", generation: 1, input: { workflow: { n: 2 } }, ...envelope },
    token: "loom-push.x.y",
    callback_url: "http://loom.test",
    deadline_unix_ms: Date.now() + 60_000,
    invocation: 1,
  };
}

// Signed as Loom.Server.Push.headers/3 does.
function request(body, { key = Buffer.from(SECRET), ts = Math.floor(Date.now() / 1000), id = "a.1", sig } = {}) {
  const text = JSON.stringify(body);
  const signature = sig ?? createHmac("sha256", key).update(`${id}.${ts}.${text}`).digest("base64");
  return new Request("http://fn.test/loom", {
    method: "POST",
    headers: { "webhook-id": id, "webhook-timestamp": String(ts), "webhook-signature": `v1,${signature}` },
    body: text,
  });
}

const handlers = {
  op: {
    1: (ctx) => ({ double: ctx.workflowInput.n * 2, deadline: typeof ctx.deadlineUnixMs }),
    2: () => { throw new Failed({ reason: "bad" }, { retryable: false }); },
  },
};

test("a signed invocation runs its handler and answers with the completion", async () => {
  const handle = createPushHandler({ secret: SECRET, handlers, logger: quiet });
  const response = await handle(request(invocation()));
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), {
    outcome: "completed", output: { double: 4, deadline: "number" }, receipt_ref: "loom-js:a",
  });

  const failed = await (await handle(request(invocation({ operation_version: "2" })))).json();
  assert.deepEqual([failed.outcome, failed.retryable], ["failed", false]);

  const missing = await (await handle(request(invocation({ operation: "other" })))).json();
  assert.deepEqual([missing.outcome, missing.output.reason], ["failed", "no_handler"]);
});

test("unsigned, wrongly signed, stale and non-POST requests are refused", async () => {
  const handle = createPushHandler({ secret: SECRET, handlers, logger: quiet });
  assert.equal((await handle(request(invocation(), { sig: "AAAA" }))).status, 401);
  assert.equal((await handle(request(invocation(), { key: Buffer.from("another-secret-0123456789") }))).status, 401);
  assert.equal((await handle(request(invocation(), { ts: Math.floor(Date.now() / 1000) - 600 }))).status, 401);
  assert.equal((await handle(new Request("http://fn.test/loom", { method: "POST", body: "{}" }))).status, 401);
  assert.equal((await handle(new Request("http://fn.test/loom"))).status, 405);
});

test("whsec_ secrets and rotation lists verify", async () => {
  const key = Buffer.from("0123456789abcdef0123456789abcdef");
  const whsec = `whsec_${key.toString("base64")}`;
  const handle = createPushHandler({ secrets: ["old-secret-0123456789abc", whsec], handlers, logger: quiet });
  assert.equal((await handle(request(invocation(), { key }))).status, 200);
  assert.throws(() => createPushHandler({ handlers }), TypeError);
  assert.throws(() => createPushHandler({ secret: SECRET, handlers: {} }), TypeError);
});

test("journal calls go back to the callback URL with the attempt token", async () => {
  const calls = [];
  const fetch = async (url, init) => {
    calls.push({ url, auth: init.headers.authorization, body: JSON.parse(init.body) });
    return new Response(JSON.stringify(calls.length === 1 ? { state: "new" } : {}), { status: 200 });
  };
  const handle = createPushHandler({
    secret: SECRET, logger: quiet, fetch,
    handlers: { op: { 1: async (ctx) => ctx.step("k", "read_only", () => 7) } },
  });
  assert.equal((await (await handle(request(invocation()))).json()).output, 7);
  assert.deepEqual(calls.map((c) => [c.url, c.auth]), [
    ["http://loom.test/v1/worker/journal_begin", "Bearer loom-push.x.y"],
    ["http://loom.test/v1/worker/journal_commit", "Bearer loom-push.x.y"],
  ]);
  assert.equal(calls[0].body.attempt_id, "a");
});

test("near the deadline the handler pauses before a new step instead of starting it", async () => {
  const begun = [];
  const fetch = async (url, init) => {
    const body = JSON.parse(init.body);
    begun.push(body.key);
    return new Response(JSON.stringify(body.kind === "sleep" ? { state: "yield" } : { state: "completed", result: 1 }));
  };
  const handle = createPushHandler({
    secret: SECRET, logger: quiet, fetch, reserveMs: 70_000,
    handlers: { op: { 1: async (ctx) => ({ remaining: ctx.remainingMs < 60_000, r: await ctx.step("k", "billable", () => 2) }) } },
  });
  const completion = await (await handle(request(invocation()))).json();
  assert.deepEqual([completion.outcome, completion.receipt_ref], ["yielded", "loom:yield:loom:continue/a"]);
  assert.deepEqual(begun, ["loom:continue/a"]);

  begun.length = 0;
  const relaxed = createPushHandler({ secret: SECRET, logger: quiet, fetch, reserveMs: 1_000,
    handlers: { op: { 1: async (ctx) => ctx.step("k", "billable", () => 2) } } });
  assert.equal((await (await relaxed(request(invocation()))).json()).outcome, "completed");
  assert.deepEqual(begun, ["k"]);
});

test("with waitUntil the handler answers 202 and completes the attempt itself", async () => {
  const posted = [];
  const fetch = async (url, init) => {
    posted.push([url, JSON.parse(init.body)]);
    return new Response("{}");
  };
  let pending;
  const handle = createPushHandler({ secret: SECRET, logger: quiet, fetch, waitUntil: (p) => { pending = p; }, handlers });
  const response = await handle(request(invocation()));
  assert.equal(response.status, 202);
  await pending;
  assert.equal(posted[0][0], "http://loom.test/v1/worker/complete");
  assert.deepEqual([posted[0][1].attempt_id, posted[0][1].outcome, posted[0][1].output.double], ["a", "completed", 4]);
});

test("the Lambda adapter passes the raw body through for signature checks", async () => {
  const req = request(invocation());
  const text = await req.text();
  const lambda = toLambdaHandler(createPushHandler({ secret: SECRET, handlers, logger: quiet }));
  const event = (body, isBase64Encoded) => ({
    requestContext: { http: { method: "POST" } }, rawPath: "/", headers: Object.fromEntries(req.headers), body, isBase64Encoded,
  });
  for (const e of [event(text, false), event(Buffer.from(text).toString("base64"), true)]) {
    const result = await lambda(e);
    assert.equal(result.statusCode, 200);
    assert.equal(JSON.parse(result.body).output.double, 4);
  }
});
