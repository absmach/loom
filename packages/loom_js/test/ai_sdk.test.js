// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// The adapter with the real Vercel AI SDK. Loads `ai` from LOOM_AI_SDK_DIR (a
// directory whose node_modules holds it) and skips otherwise, so loom-sdk keeps
// no dependency. With LOOM_URL as well, a worker runs generateText inside a real
// Loom attempt, loses it after the paid calls, and a second attempt finishes
// without calling the model or the tool again.
import { test } from "node:test";
import assert from "node:assert/strict";
import { createRequire } from "node:module";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { Client, Worker } from "../src/index.js";
import { journaledModel, journaledTools } from "../src/ai.js";
import { FakeContext, Journal } from "./fake_context.js";

const DIR = process.env.LOOM_AI_SDK_DIR;
const LOOM_URL = process.env.LOOM_URL;
let ai;
let mock;
let mcp;
if (DIR) {
  const require = createRequire(join(DIR, "package.json"));
  ai = await import(pathToFileURL(require.resolve("ai")).href);
  mock = await import(pathToFileURL(require.resolve("ai/test")).href);
  try {
    mcp = await import(pathToFileURL(require.resolve("@ai-sdk/mcp")).href);
  } catch {
    mcp = undefined; // @ai-sdk/mcp is optional: its test is skipped
  }
}

const usage = { inputTokens: { total: 5, noCache: 5 }, outputTokens: { total: 3, text: 3 } };
const stop = { unified: "stop", raw: "stop" };

// Calls the search tool first, then answers with what it returned.
function agentModel() {
  return new mock.MockLanguageModelV4({
    provider: "mock",
    modelId: "agent-1",
    doGenerate: async ({ prompt }) => {
      const result = prompt.flatMap((m) => (Array.isArray(m.content) ? m.content : [])).find((p) => p.type === "tool-result");
      if (!result) {
        return {
          content: [{ type: "tool-call", toolCallId: "call-1", toolName: "search", input: JSON.stringify({ q: "loom" }) }],
          finishReason: { unified: "tool-calls", raw: "tool_calls" }, usage, warnings: [],
        };
      }
      return {
        content: [{ type: "text", text: `found ${JSON.stringify(result.output.value)}` }],
        finishReason: stop, usage, warnings: [],
        response: { id: "r2", timestamp: new Date(0), modelId: "agent-1" },
      };
    },
  });
}

function searchTool(counter) {
  return ai.tool({
    description: "Search documents",
    inputSchema: ai.jsonSchema({ type: "object", properties: { q: { type: "string" } }, required: ["q"] }),
    execute: async ({ q }) => {
      counter.searches += 1;
      return { hits: [`${q}-doc`] };
    },
  });
}

async function research(ctx, model, counter) {
  const { text, steps } = await ai.generateText({
    model: journaledModel(ctx, model),
    tools: journaledTools(ctx, { search: searchTool(counter) }, { effects: { search: "read_only" } }),
    stopWhen: ai.stepCountIs(4),
    prompt: "What is loom?",
  });
  return { text, steps: steps.length };
}

test("generateText with a tool loop reuses every recorded call", { skip: !DIR }, async () => {
  const journal = new Journal();
  const model = agentModel();
  const counter = { searches: 0 };
  const first = await research(new FakeContext(journal), model, counter);
  assert.deepEqual(first, { text: 'found {"hits":["loom-doc"]}', steps: 2 });
  assert.deepEqual([model.doGenerateCalls.length, counter.searches], [2, 1]);
  assert.deepEqual([...journal.entries.keys()], ["model/0", "tool/search/call-1", "model/1"]);

  const again = await research(new FakeContext(journal), model, counter);
  assert.deepEqual(again, first);
  assert.deepEqual([model.doGenerateCalls.length, counter.searches], [2, 1]);
});

// An MCP server in memory: one "search" tool, answered over the client's transport.
function mcpTransport(counter) {
  const transport = {
    async start() {},
    async close() {},
    async send(message) {
      if (message.id === undefined) return;
      const reply = (result) => queueMicrotask(() => transport.onmessage?.({ jsonrpc: "2.0", id: message.id, result }));
      if (message.method === "initialize") {
        return reply({ protocolVersion: message.params.protocolVersion, capabilities: { tools: {} },
          serverInfo: { name: "docs", version: "1" } });
      }
      if (message.method === "tools/list") {
        return reply({ tools: [{ name: "search", inputSchema: { type: "object", properties: { q: { type: "string" } } } }] });
      }
      if (message.method === "tools/call") {
        counter.searches += 1;
        return reply({ content: [{ type: "text", text: `${message.params.arguments.q}-doc` }] });
      }
      queueMicrotask(() => transport.onmessage?.({ jsonrpc: "2.0", id: message.id, error: { code: -32601, message: "no" } }));
    },
  };
  return transport;
}

test("MCP client tools are journaled like any tool", { skip: !mcp }, async () => {
  const journal = new Journal();
  const model = agentModel();
  const counter = { searches: 0 };
  const run = async (ctx) => {
    const client = await mcp.createMCPClient({ transport: mcpTransport(counter) });
    try {
      const { steps } = await ai.generateText({
        model: journaledModel(ctx, model),
        tools: journaledTools(ctx, await client.tools(), { effects: { search: "read_only" } }),
        stopWhen: ai.stepCountIs(4),
        prompt: "What is loom?",
      });
      return steps.length;
    } finally {
      await client.close();
    }
  };
  assert.equal(await run(new FakeContext(journal)), 2);
  assert.equal(await run(new FakeContext(journal)), 2);
  assert.deepEqual([model.doGenerateCalls.length, counter.searches], [2, 1]);
  assert.deepEqual([...journal.entries.keys()], ["model/0", "tool/search/call-1", "model/1"]);
});

test("streamText streams live, then replays the recorded stream", { skip: !DIR }, async () => {
  const parts = [
    { type: "stream-start", warnings: [] },
    { type: "text-start", id: "t" },
    ...["Lo", "om", "!"].map((delta) => ({ type: "text-delta", id: "t", delta })),
    { type: "text-end", id: "t" },
    { type: "finish", usage, finishReason: stop },
  ];
  const model = new mock.MockLanguageModelV4({
    doStream: async () => ({ stream: mock.convertArrayToReadableStream(parts) }),
  });
  const journal = new Journal();
  const stream = async () => {
    const result = ai.streamText({ model: journaledModel(new FakeContext(journal), model), prompt: "hi" });
    const chunks = [];
    for await (const chunk of result.textStream) chunks.push(chunk);
    return { chunks, text: await result.text };
  };
  const live = await stream();
  assert.deepEqual(live, { chunks: ["Lo", "om", "!"], text: "Loom!" });
  const replay = await stream();
  assert.equal(replay.text, "Loom!");
  assert.equal(model.doStreamCalls.length, 1);
});

async function approvedResearch(ctx, model, counter) {
  const { text } = await ai.generateText({
    model: journaledModel(ctx, model),
    tools: journaledTools(ctx, { search: searchTool(counter) }, { effects: { search: "read_only" }, approval: { search: true } }),
    stopWhen: ai.stepCountIs(4),
    prompt: "What is loom?",
  });
  return text;
}

test("a tool needing approval pauses the tool loop until a person answers", { skip: !DIR }, async () => {
  const journal = new Journal();
  const model = agentModel();
  const counter = { searches: 0 };
  // The question pauses the step; the SDK may catch it, but the next call refuses.
  await assert.rejects(approvedResearch(new FakeContext(journal), model, counter), { name: "Yield" });
  assert.deepEqual([model.doGenerateCalls.length, counter.searches], [1, 0]);
  assert.deepEqual([...journal.entries.keys()], ["model/0"]);

  journal.answers = { "tool/search/call-1/approval": { approved: true, input: { q: "durable" } } };
  assert.equal(await approvedResearch(new FakeContext(journal), model, counter), 'found {"hits":["durable-doc"]}');
  assert.deepEqual([model.doGenerateCalls.length, counter.searches], [2, 1]);
});

test("a tool approval is asked on Loom and answered through the API", { skip: !(DIR && LOOM_URL), timeout: 60_000 }, async () => {
  const app = new Client({ url: LOOM_URL, token: "app" });
  const model = agentModel();
  const counter = { searches: 0 };
  const handler = async (ctx) => {
    if (ctx.workflowInput.mode !== "approval") return { skipped: true };
    return { text: await approvedResearch(ctx, model, counter) };
  };
  const worker = new Worker(new Client({ url: LOOM_URL, token: "worker" }), { "agent.research": { 1: handler } },
    { name: `ai-approval-${Date.now()}`, logger: { info() {}, warn() {}, error() {} } });
  const id = `js-ai-approval-${Date.now()}`;
  const { workflow_id: runId } = await app.submit({ command_id: id, workflow: "research", version: "1", host_run_id: id, input: { mode: "approval" } });

  let run;
  for (let i = 0; i < 100 && !run?.questions?.length; i++) {
    await worker.runOnce();
    run = await app.getRun(runId);
    if (!run.questions?.length) await new Promise((r) => setTimeout(r, 100));
  }
  assert.deepEqual(run.questions[0].question, { tool: "search", input: { q: "loom" }, tool_call_id: "call-1" });
  assert.equal(counter.searches, 0);
  await app.answer(runId, { command_id: `${id}-yes`, step_id: run.steps[0].id, answer: { approved: true } });

  for (let i = 0; i < 100; i++) {
    await worker.runOnce();
    run = await app.getRun(runId);
    if (run.status === "completed") break;
    await new Promise((r) => setTimeout(r, 100));
  }
  assert.equal(run.status, "completed");
  assert.deepEqual(run.steps[0].output, { text: 'found {"hits":["loom-doc"]}' });
  assert.deepEqual([model.doGenerateCalls.length, counter.searches], [2, 1]);
});

test("a lost attempt after paid calls resumes on Loom without repeating them", { skip: !(DIR && LOOM_URL), timeout: 60_000 }, async () => {
  const app = new Client({ url: LOOM_URL, token: "app" });
  const model = agentModel();
  const counter = { searches: 0 };
  const handler = async (ctx) => {
    if (ctx.workflowInput.mode !== "ai") return { skipped: true };
    const answer = await research(ctx, model, counter);
    if (ctx.generation === 1) throw new Error("worker lost after the paid calls");
    return answer;
  };
  const worker = new Worker(new Client({ url: LOOM_URL, token: "worker" }), { "agent.research": { 1: handler } },
    { name: `ai-${Date.now()}`, logger: { info() {}, warn() {}, error() {} } });
  const id = `js-ai-${Date.now()}`;
  const { workflow_id: runId } = await app.submit({ command_id: id, workflow: "research", version: "1", host_run_id: id, input: { mode: "ai" } });

  let run;
  for (let i = 0; i < 200; i++) {
    await worker.runOnce();
    run = await app.getRun(runId);
    if (run.status === "completed") break;
    await new Promise((r) => setTimeout(r, 100));
  }
  assert.equal(run.status, "completed");
  assert.deepEqual(run.steps[0].output, { text: 'found {"hits":["loom-doc"]}', steps: 2 });
  assert.deepEqual([model.doGenerateCalls.length, counter.searches], [2, 1]);
  const attempts = [...run.steps[0].attempts].sort((a, b) => a.number - b.number);
  assert.equal(attempts.length, 2);
  assert.equal(attempts[0].retry.reason, "worker_lost");
});
