// The push handler without a server: signatures, routing and completions.
import { test } from "node:test";
import assert from "node:assert/strict";
import { createHmac } from "node:crypto";
import { Failed, createPushHandler } from "../src/index.js";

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
