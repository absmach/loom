// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// The test kit against a dev server (LOOM_DEV_URL; scripts/check_python_worker.py
// starts one on scripts/fixtures/test_kit).
import { test } from "node:test";
import assert from "node:assert/strict";
import { StepError } from "../src/index.js";
import { TestEnv } from "../src/testing.js";

const skip = !process.env.LOOM_DEV_URL && "LOOM_DEV_URL is not set";
const DAY = 86_400_000;

// One handler, several behaviours chosen by the run's input.
async function agent(ctx) {
  const { mode } = ctx.workflowInput;
  if (mode === "sleepy") {
    const found = await ctx.step("search", "read_only", () => ({ hits: 1 }));
    await ctx.sleep("cool-down", 3 * DAY);
    return { found, sent: await ctx.step("send", "idempotent_mutation", () => "sent") };
  }
  if (mode === "ask") return ctx.ask("refund", { amount: 120 }, { answerSchema: { type: "object" } });
  if (mode === "charge") return { charge: await ctx.step("charge", "idempotent_mutation", ({ idempotencyKey }) => `charged:${idempotencyKey}`) };
  if (mode === "retry") {
    try {
      return { value: await ctx.step("flaky", "read_only", () => "live", { retry: { maxAttempts: 3, initialDelayMs: 60_000 }, waitMs: 0 }) };
    } catch (error) {
      if (!(error instanceof StepError)) throw error;
      return { gaveUp: error.result.reason };
    }
  }
  throw new Error(mode);
}

const HANDLERS = { "kit.agent": { 1: agent } };

test("a run that sleeps for days finishes at once, its earlier calls replayed", { skip }, async () => {
  const run = await new TestEnv().run("kit", "1", { mode: "sleepy" }, HANDLERS);
  assert.equal(run.status, "completed");
  assert.deepEqual(run.output, { found: { hits: 1 }, sent: "sent" });
  assert.deepEqual(run.ran, { search: 1, send: 1 });
});

test("mocks replace calls and are journaled", { skip }, async () => {
  const run = await new TestEnv().run("kit", "1", { mode: "sleepy" }, HANDLERS,
    { mocks: { search: { hits: 9 }, send: () => "mocked" } });
  assert.deepEqual(run.output, { found: { hits: 9 }, sent: "mocked" });
  assert.deepEqual(run.ran, { search: 0, send: 0 });
  assert.deepEqual((await run.journal("agent")).find((e) => e.key === "search").result, { hits: 9 });
});

test("a run waiting for an answer is returned, then resumed once answered", { skip }, async () => {
  const run = await new TestEnv().run("kit", "1", { mode: "ask" }, HANDLERS);
  assert.equal(run.status, "waiting");
  assert.deepEqual(run.questions[0].question, { amount: 120 });
  assert.equal((await run.resume()).status, "waiting");
  await (await run.answer("agent", { approved: true })).resume();
  assert.deepEqual([run.status, run.output], ["completed", { answered: true, answer: { approved: true } }]);
});

test("a crash after the call runs it again with the same idempotency key", { skip }, async () => {
  const env = new TestEnv();
  await env.injectFault({ kind: "crash", key: "charge", at: "after_call" });
  const run = await env.run("kit", "1", { mode: "charge" }, HANDLERS);
  assert.equal(run.status, "completed");
  assert.equal(run.ran.charge, 2);
  assert.match(run.output.charge, /^charged:/);
});

test("a mock that throws drives the call's retry policy", { skip }, async () => {
  let failures = 2;
  const run = await new TestEnv().run("kit", "1", { mode: "retry" }, HANDLERS, {
    mocks: { flaky: () => { if (failures-- > 0) throw new Error("down"); return "recovered"; } },
  });
  assert.deepEqual(run.output, { value: "recovered" });
  assert.equal((await run.journal("agent")).find((e) => e.key === "flaky").tries, 2);
  const gaveUp = await new TestEnv().run("kit", "1", { mode: "retry" }, HANDLERS, { mocks: { flaky: new Error("down") } });
  assert.deepEqual(gaveUp.output, { gaveUp: "retries_exhausted" });
});
