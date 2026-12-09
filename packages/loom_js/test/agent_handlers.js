// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Handlers shared by the integration tests and the crashing worker process.
import { appendFileSync, readFileSync } from "node:fs";
import { Failed } from "../src/index.js";

export const CRASH_EXIT = 3;

// A fake paid call: append it to the run's log so tests can count real calls.
function provider(ctx, name) {
  appendFileSync(ctx.workflowInput.log, `${name} ${ctx.generation}\n`);
  return { called: name };
}

async function research(ctx) {
  const { mode } = ctx.workflowInput;
  if (mode === "sleep") {
    await ctx.step("before", "read_only", () => provider(ctx, "before"));
    await ctx.sleep("nap", 200);
    await ctx.step("after", "read_only", () => provider(ctx, "after"));
    return { slept: true };
  }
  if (mode === "wait") {
    const { signalled, value } = await ctx.wait("approval", "approved", 60_000);
    return { signalled, value };
  }
  if (mode === "map") {
    // Concurrent journaled calls, a sleep (a new attempt replays them), then children.
    const look = (item) => { provider(ctx, `look/${item}`); return item * 10; };
    const first = await ctx.map("look", [1, 2, 3, 4], look, { concurrency: 2 });
    await ctx.sleep("between", 50);
    const again = await ctx.map("look", [1, 2, 3, 4], look, { concurrency: 2 });
    const kids = await ctx.fanOut("kids", "leaf", [{ n: 1 }, { n: 2 }]);
    return { first, again, kids: kids.map((k) => k.output) };
  }
  if (mode === "big") {
    // Far over Loom's 64 KiB value and 128 KiB request limits: offloaded.
    const { doc } = ctx.workflowInput;
    const shouted = await ctx.step("shout", "read_only", () => doc.toUpperCase(), { input: { doc } });
    return { length: shouted.length, doc: shouted };
  }
  if (mode === "replay") {
    // Inputs with floats, Unicode and nested objects, digested as Loom does.
    const hits = await ctx.step("search", "read_only", () => provider(ctx, "search"),
      { input: { q: "café ☕", limit: 2.5, filters: { z: [1, null, true], a: {} } } });
    const charge = await ctx.step("charge", "idempotent_mutation", () => provider(ctx, "charge"), { input: { amount: 5 } });
    return { hits, charge };
  }
  if (mode === "retry") {
    const flaky = (name, fails) => () => {
      provider(ctx, name);
      const runs = readFileSync(ctx.workflowInput.log, "utf8").split("\n").filter((l) => l.startsWith(`${name} `)).length;
      if (runs <= fails) throw new Error(`${name} down`);
      return name;
    };
    // Short backoffs wait in the worker; a long one pauses the step.
    const quick = await ctx.step("quick", "read_only", flaky("quick", 2), { retry: { maxAttempts: 3, initialDelayMs: 20 } });
    const slow = await ctx.step("slow", "read_only", flaky("slow", 1),
      { retry: { maxAttempts: 2, initialDelayMs: 1200 }, waitMs: 0 });
    return { quick, slow };
  }
  if (mode === "question") {
    const { answered, answer } = await ctx.ask("refund", { amount: 120 },
      { answerSchema: { type: "object", required: ["approved"] } });
    return { answered, answer };
  }
  if (mode === "spawn") {
    for (const n of [1, 2]) await ctx.spawn(`leaf/${n}`, "leaf", { n });
    const results = await ctx.join("all", ["leaf/1", "leaf/2"]);
    return Object.fromEntries(Object.entries(results).map(([k, v]) => [k, v.output]));
  }
  if (mode === "ask") {
    const { value: question } = await ctx.wait("q1", "question", 60_000);
    await ctx.respond("q1", { answer: question.q.toUpperCase() });
    return { asked: question.q };
  }
  if (mode === "stream") {
    for (const text of ["Hel", "lo", "!"]) await ctx.emit("tokens", { text });
    return { text: "Hello!" };
  }
  if (mode === "final") throw new Failed({ reason: "invalid request" }, { retryable: false });
  if (mode === "progress") {
    // Busy in-process (no pause), answering queries until told to stop.
    let polls = 0;
    ctx.onQuery("progress", (args) => ({ polls, echo: args }));
    for (let n = 0; n < 150; n++) {
      polls = n;
      if (await ctx.receive(`stop-${n}`, { timeoutMs: 0 })) return { stoppedAfter: n };
      await new Promise((resolve) => setTimeout(resolve, 200));
    }
    return { stoppedAfter: null };
  }
  if (mode === "chat") {
    const first = await ctx.receive("m1", { timeoutMs: 60_000 });
    const second = await ctx.receive("m2", { timeoutMs: 60_000 });
    return { heard: [first.value, second.value] };
  }

  const plan = await ctx.step("plan", "billable", () => provider(ctx, "plan"), { input: { q: "loom" } });
  await ctx.step("search/0", "read_only", () => provider(ctx, "search/0"));
  await ctx.step("search/1", "read_only", async () => provider(ctx, "search/1"));
  if (ctx.generation === 1 && mode === "kill") process.exit(CRASH_EXIT); // Loom only sees the lease lapse
  if (ctx.generation === 1 && mode === "raise") throw new Error("worker lost between calls");
  const answer = await ctx.step("answer", "billable", () => provider(ctx, "answer"));
  return { plan, answer };
}

const leaf = (ctx) => ({ echo: ctx.workflowInput.n });

export const HANDLERS = { "agent.research": { 1: research }, "leaf.echo": { 1: leaf } };
