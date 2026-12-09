// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// The AI SDK adapter against an in-memory journal with Loom's step semantics:
// a completed key returns its record, a changed input is a divergence, and an
// error inside the step leaves the entry open.
import { test } from "node:test";
import assert from "node:assert/strict";
import { estimateTokens, journaledModel, journalMiddleware, journaledTools, totalTokens, uncertainToolResult, rejectedToolResult, TOOL_APPROVAL_SCHEMA } from "../src/ai.js";
import { EffectUncertain } from "../src/context.js";
import { FakeContext, Journal } from "./fake_context.js";

const usage = { inputTokens: { total: 3 }, outputTokens: { total: 2 } };

function fakeModel(script) {
  const model = {
    specificationVersion: "v4",
    provider: "fake",
    modelId: "m-1",
    supportedUrls: {},
    generated: 0,
    streamed: 0,
    async doGenerate(params) {
      model.generated += 1;
      return {
        content: [{ type: "text", text: script.text ?? `answer to ${params.prompt[0].content}` }],
        finishReason: { unified: "stop", raw: "stop" },
        usage,
        warnings: [],
        request: { body: "x".repeat(1000) },
        response: { id: "r1", timestamp: new Date(1_700_000_000_000), modelId: "m-1", body: { big: true } },
      };
    },
    async doStream() {
      model.streamed += 1;
      const parts = script.parts ?? [];
      return {
        stream: new ReadableStream({ start(c) { for (const p of parts) c.enqueue(p); c.close(); } }),
        response: { headers: { "x-id": "s1" } },
      };
    },
  };
  return model;
}

const prompt = (text) => ({ prompt: [{ role: "user", content: text }], maxOutputTokens: 10 });

async function read(stream) {
  const out = [];
  const reader = stream.getReader();
  for (;;) {
    const { done, value } = await reader.read();
    if (done) return out;
    out.push(value);
  }
}

test("a generate call runs once; a later attempt reuses its record without calling the model", async () => {
  const journal = new Journal();
  const model = fakeModel({});
  const first = new FakeContext(journal);
  const a = await journaledModel(first, model).doGenerate(prompt("hi"));
  assert.equal(model.generated, 1);
  assert.equal(first.calls[0].key, "model/0");
  assert.equal(first.calls[0].effect, "billable");
  assert.equal(first.calls[0].input.model, "fake/m-1");
  assert.match(first.calls[0].input.params_sha256, /^[0-9a-f]{64}$/);
  assert.equal(a.request.body, undefined, "raw bodies are not recorded by default");

  const second = new FakeContext(journal);
  const b = await journaledModel(second, model).doGenerate(prompt("hi"));
  assert.equal(model.generated, 1);
  assert.deepEqual(b.content, a.content);
  assert.ok(b.response.timestamp instanceof Date);
  assert.equal(b.response.timestamp.getTime(), 1_700_000_000_000);
});

test("calls are keyed in order; a different prompt under the same key diverges", async () => {
  const journal = new Journal();
  const model = fakeModel({});
  const ctx = new FakeContext(journal);
  const wrapped = journaledModel(ctx, model, { prefix: "llm", effect: "read_only" });
  await wrapped.doGenerate(prompt("one"));
  await wrapped.doGenerate(prompt("two"));
  assert.deepEqual(ctx.calls.map((c) => [c.key, c.effect]), [["llm/0", "read_only"], ["llm/1", "read_only"]]);
  assert.notEqual(ctx.calls[0].input.params_sha256, ctx.calls[1].input.params_sha256);

  await assert.rejects(journaledModel(new FakeContext(journal), model, { prefix: "llm", effect: "read_only" })
    .doGenerate(prompt("changed")), /journal_divergence/);
  assert.equal(model.generated, 2);
});

test("a stream passes parts through live, records them compacted, and replays them", async () => {
  const parts = [
    { type: "stream-start", warnings: [] },
    { type: "response-metadata", id: "r", timestamp: new Date(5), modelId: "m-1" },
    { type: "text-start", id: "t" },
    { type: "text-delta", id: "t", delta: "Hel" },
    { type: "text-delta", id: "t", delta: "lo" },
    { type: "text-end", id: "t" },
    { type: "finish", usage, finishReason: { unified: "stop", raw: "stop" } },
  ];
  const journal = new Journal();
  const model = fakeModel({ parts });
  const live = await journaledModel(new FakeContext(journal), model).doStream(prompt("s"));
  assert.deepEqual(live.response, { headers: { "x-id": "s1" } });
  assert.deepEqual(await read(live.stream), parts);
  assert.equal(model.streamed, 1);

  const replay = await journaledModel(new FakeContext(journal), model).doStream(prompt("s"));
  const replayed = await read(replay.stream);
  assert.equal(model.streamed, 1);
  assert.deepEqual(replayed.filter((p) => p.type === "text-delta"), [{ type: "text-delta", id: "t", delta: "Hello" }]);
  assert.ok(replayed[1].timestamp instanceof Date);
  assert.deepEqual(replay.response, { headers: { "x-id": "s1" } });
});

test("a provider error in the stream leaves the entry open and reaches the reader", async () => {
  const journal = new Journal();
  const model = fakeModel({ parts: [{ type: "text-start", id: "t" }, { type: "error", error: new Error("overloaded") }] });
  const { stream } = await journaledModel(new FakeContext(journal), model).doStream(prompt("e"));
  await assert.rejects(read(stream), /overloaded/);
  assert.equal(journal.entries.get("model/0").state, "open");
});

test("tool executions are keyed by call ID, use their declared effect, and are reused", async () => {
  const journal = new Journal();
  let searches = 0;
  let sends = 0;
  const tools = {
    search: { description: "s", inputSchema: {}, execute: async ({ q }) => { searches += 1; return { hits: [q] }; } },
    send: { description: "m", inputSchema: {}, execute: async function* () { sends += 1; yield { sent: false }; yield { sent: true }; } },
    client: { description: "c", inputSchema: {} },
  };
  const ctx = new FakeContext(journal);
  const wrapped = journaledTools(ctx, tools, { effects: { search: "read_only" } });
  assert.equal(wrapped.client, tools.client);
  assert.deepEqual(await wrapped.search.execute({ q: "loom" }, { toolCallId: "c1", messages: [] }), { hits: ["loom"] });
  assert.deepEqual(await wrapped.send.execute({ to: "a" }, { toolCallId: "c2", messages: [] }), { sent: true });
  assert.deepEqual(ctx.calls.map((c) => [c.key, c.effect]),
    [["tool/search/c1", "read_only"], ["tool/send/c2", "uncertain_mutation"]]);

  const again = journaledTools(new FakeContext(journal), tools, { effects: { search: "read_only" } });
  assert.deepEqual(await again.search.execute({ q: "loom" }, { toolCallId: "c1", messages: [] }), { hits: ["loom"] });
  assert.deepEqual(await again.send.execute({ to: "a" }, { toolCallId: "c2", messages: [] }), { sent: true });
  assert.deepEqual([searches, sends], [1, 1]);
});

test("the middleware form journals the same way", async () => {
  const journal = new Journal();
  const model = fakeModel({});
  const middleware = journalMiddleware(new FakeContext(journal));
  const params = prompt("m");
  const result = await middleware.wrapGenerate({ doGenerate: () => model.doGenerate(params), doStream: () => model.doStream(params), params, model });
  assert.equal(result.content[0].text, "answer to m");
  assert.equal(middleware.specificationVersion, "v4");
  assert.equal(journal.entries.get("model/0").state, "completed");
});

test("journaled tools receive the entry's idempotency key", async () => {
  const ctx = {
    signal: new AbortController().signal,
    step: async (key, effect, fn) => fn({ idempotencyKey: `idem-${key}` }),
  };
  let seen;
  const tools = journaledTools(ctx, { pay: { execute: async (input, options) => { seen = options.loomIdempotencyKey; return 1; } } });
  await tools.pay.execute({}, { toolCallId: "c9", messages: [] });
  assert.equal(seen, "idem-tool/pay/c9");
});

test("a tool call that may have taken effect tells the model instead of failing", async () => {
  const unsure = new EffectUncertain("tool/email/c1", { reason: "outcome_unknown", idempotency_key: "loom_k" });
  const ctx = { step: async () => { throw unsure; }, signal: undefined };
  const tools = journaledTools(ctx, { email: { execute: async () => assert.fail("sent again") } });
  assert.deepEqual(await tools.email.execute({ to: "a" }, { toolCallId: "c1" }), uncertainToolResult(unsure));
  assert.equal(uncertainToolResult(unsure).loom_outcome, "unknown");

  const strict = journaledTools(ctx, { email: { execute: async () => 1 } }, {
    onUncertain: (error) => { throw error; },
  });
  await assert.rejects(strict.email.execute({}, { toolCallId: "c1" }), EffectUncertain);
});

test("a tool needing approval asks first, then runs once with the approved input", async () => {
  const journal = new Journal();
  const refunds = [];
  const tools = {
    refund: { needsApproval: true, execute: async (input) => { refunds.push(input); return { refunded: input.amount }; } },
    email: { execute: async (input) => ({ sent: input.to }) },
  };
  const options = { approval: { refund: true, email: (input) => !input.to.endsWith("@us.com") } };

  // First attempt: the question pauses the step; the tool does not run.
  const first = new FakeContext(journal);
  const wrapped = journaledTools(first, tools, options);
  assert.equal("needsApproval" in wrapped.refund, false);
  await assert.rejects(wrapped.refund.execute({ amount: 120 }, { toolCallId: "c1" }), { name: "Yield" });
  assert.deepEqual(first.asked[0], { key: "tool/refund/c1/approval", question: { tool: "refund", input: { amount: 120 }, tool_call_id: "c1" },
    answerSchema: TOOL_APPROVAL_SCHEMA, timeoutMs: 604_800_000 });
  assert.deepEqual(refunds, []);

  // A person approves with a smaller amount: the tool runs once with it.
  journal.answers = { "tool/refund/c1/approval": { approved: true, input: { amount: 100 } } };
  const second = journaledTools(new FakeContext(journal), tools, options);
  assert.deepEqual(await second.refund.execute({ amount: 120 }, { toolCallId: "c1" }), { refunded: 100 });
  const third = journaledTools(new FakeContext(journal), tools, options);
  assert.deepEqual(await third.refund.execute({ amount: 120 }, { toolCallId: "c1" }), { refunded: 100 });
  assert.deepEqual(refunds, [{ amount: 100 }]);

  // The rule decides from the input: an internal address needs no question.
  assert.deepEqual(await third.email.execute({ to: "a@us.com" }, { toolCallId: "c2" }), { sent: "a@us.com" });
});

test("a declined or unanswered tool call tells the model and never runs", async () => {
  const journal = new Journal();
  journal.answers = { "tool/refund/c1/approval": { approved: false, reason: "too large" }, "tool/refund/c2/approval": "timeout" };
  const tools = journaledTools(new FakeContext(journal), { refund: { execute: async () => assert.fail("refunded") } },
    { approval: { refund: true } });
  assert.deepEqual(await tools.refund.execute({ amount: 1 }, { toolCallId: "c1" }), rejectedToolResult({ reason: "too large" }));
  assert.deepEqual(await tools.refund.execute({ amount: 1 }, { toolCallId: "c2" }),
    { loom_outcome: "rejected", message: "A person declined this tool call. It was not run.", reason: "no answer in time" });

  const strict = journaledTools(new FakeContext(journal), { refund: { execute: async () => 1 } },
    { approval: { refund: true }, onRejected: (answer) => { throw new Error(`declined: ${answer.reason}`); } });
  await assert.rejects(strict.refund.execute({}, { toolCallId: "c1" }), /declined: too large/);
});

test("model calls take rate-limit units first and settle by total tokens, once", async () => {
  const journal = new Journal();
  const model = fakeModel({});
  const rateLimit = [{ limiter: "rpm" }, { limiter: "tpm", units: estimateTokens, limitKey: "acct", settle: "tokens" }];
  const first = new FakeContext(journal);
  await journaledModel(first, model, { rateLimit }).doGenerate(prompt("hi"));
  const estimate = Math.ceil(JSON.stringify(prompt("hi").prompt).length / 4) + 10;
  assert.deepEqual(first.taken, [
    { key: "model/0/rate/rpm", limiter: "rpm", units: 1, limitKey: undefined },
    { key: "model/0/rate/tpm", limiter: "tpm", units: estimate, limitKey: "acct" },
    { key: "model/0/rate/tpm:settle", settled: 5 },
  ]);
  // A later attempt reuses the call, the grants and the settlement.
  const second = new FakeContext(journal);
  await journaledModel(second, model, { rateLimit }).doGenerate(prompt("hi"));
  assert.deepEqual(second.taken, []);
  assert.equal(model.generated, 1);
});

test("a streamed call settles by the usage of its finish part", async () => {
  const parts = [{ type: "text-delta", id: "t", delta: "ok" }, { type: "finish", usage: { totalTokens: 9 } }];
  const ctx = new FakeContext(new Journal());
  const { stream } = await journaledModel(ctx, fakeModel({ parts }), { rateLimit: { limiter: "tpm", units: 4, settle: "tokens" } })
    .doStream(prompt("hi"));
  await read(stream);
  assert.deepEqual(ctx.taken.map((t) => t.settled ?? t.units), [4, 9]);
});

test("a cached model passes its cache request to every call", async () => {
  const ctx = new FakeContext(new Journal());
  await journaledModel(ctx, fakeModel({}), { cache: { ttlMs: 60_000 } }).doGenerate(prompt("hi"));
  assert.deepEqual(ctx.calls[0].cache, { ttlMs: 60_000 });
});

test("totalTokens reads both usage shapes", () => {
  assert.equal(totalTokens({ totalTokens: 7 }), 7);
  assert.equal(totalTokens({ inputTokens: { total: 3 }, outputTokens: { total: 2 } }), 5);
  assert.equal(totalTokens({ inputTokens: 4 }), 4);
  assert.equal(totalTokens(undefined), null);
});
