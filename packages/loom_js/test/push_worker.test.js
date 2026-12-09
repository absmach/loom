// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Loom invokes a push function (no polling worker): runs against the host started by
// scripts/check_python_worker.py, which points its push endpoint at LOOM_PUSH_PORT.
import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { Client, createPushHandler, toNodeHandler } from "../src/index.js";

const LOOM_URL = process.env.LOOM_URL;
const PORT = Number(process.env.LOOM_PUSH_PORT);
const skip = !(LOOM_URL && PORT);
const calls = new Map();

// One paid journaled call. Mode "lose" throws after it on the first invocation,
// as a function killed between calls would.
async function agent(ctx) {
  const { mode, id } = ctx.workflowInput;
  if (mode === "slow") {
    for (let i = 0; i < 4; i++) {
      await ctx.step(`slow/${i}`, "billable", async () => {
        calls.set(`${id}/${i}`, (calls.get(`${id}/${i}`) ?? 0) + 1);
        await new Promise((r) => setTimeout(r, 300));
        return i;
      });
    }
    return { steps: 4 };
  }
  const answer = await ctx.step("call", "billable", () => {
    calls.set(id, (calls.get(id) ?? 0) + 1);
    return { answer: 42 };
  });
  if (mode === "lose" && ctx.generation === 1) throw new Error("function lost after the paid call");
  return { ...answer, generation: ctx.generation };
}

let server;
before(async () => {
  if (skip) return;
  // The host gives each invocation 30 s; keeping 29.6 s in hand makes the function
  // pause after about 400 ms of work, so long work spans several invocations.
  const handle = createPushHandler({
    secret: process.env.LOOM_PUSH_SECRET, handlers: { "push.agent": { 1: agent } }, logger: { error() {} },
    reserveMs: 29_600,
  });
  server = createServer(toNodeHandler(handle));
  await new Promise((resolve) => server.listen(PORT, "127.0.0.1", resolve));
});
after(() => server?.close());

const app = () => new Client({ url: LOOM_URL, token: "app" });

async function pushRun(mode) {
  const id = `js-push-${mode}-${Date.now()}`;
  const { workflow_id: runId } = await app().submit({
    command_id: id, workflow: "push_research", version: "1", host_run_id: id, input: { mode, id },
  });
  for (let i = 0; i < 200; i++) {
    const current = await app().getRun(runId);
    if (current.status === "completed") return { id, run: current };
    await new Promise((r) => setTimeout(r, 100));
  }
  assert.fail("push run did not complete");
}

test("Loom invokes the function, which journals through its attempt token", { skip }, async () => {
  const { id, run } = await pushRun("ok");
  assert.deepEqual(run.steps[0].output, { answer: 42, generation: 1 });
  assert.equal(calls.get(id), 1);
});

test("a lost invocation is replaced and the paid call is not repeated", { skip }, async () => {
  const { id, run } = await pushRun("lose");
  assert.deepEqual(run.steps[0].output, { answer: 42, generation: 2 });
  assert.equal(calls.get(id), 1);
  const attempts = [...run.steps[0].attempts].sort((a, b) => a.number - b.number);
  assert.equal(attempts.length, 2);
  assert.equal(attempts[0].retry.reason, "worker_lost");
});

test("work longer than an invocation pauses near the deadline and resumes without repeats", { skip }, async () => {
  const { id, run } = await pushRun("slow");
  assert.deepEqual(run.steps[0].output, { steps: 4 });
  assert.deepEqual([0, 1, 2, 3].map((i) => calls.get(`${id}/${i}`)), [1, 1, 1, 1]);
  const statuses = [...run.steps[0].attempts].sort((a, b) => a.number - b.number).map((a) => a.status);
  assert.ok(statuses.length >= 2 && statuses.slice(0, -1).every((s) => s === "yielded"), statuses.join(","));
  assert.equal(statuses.at(-1), "completed");
});
