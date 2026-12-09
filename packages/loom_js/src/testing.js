// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// A test kit for workers: run a workflow against a local Loom dev server with the
// handlers under test, in this process, and inspect what happened.
//
//   import { TestEnv } from "loom-sdk/testing";
//   const env = new TestEnv();                 // LOOM_DEV_URL, or http://127.0.0.1:7070
//   const run = await env.run("research", "1", { topic: "loom" },
//     { "agent.research": { 1: research } }, { mocks: { search: { hits: 3 } } });
//   assert.equal(run.status, "completed");
//   assert.equal(run.ran.search ?? 0, 0);       // mocked: the call did not run
//
// The dev server (`mix loom.serve --workflows DIR`) is the real engine on memory
// storage with a virtual clock, so journaling, replay, retries, pauses and faults
// behave as in production. `run` drives the run until it finishes or waits for
// someone: it works every attempt the handlers can take and skips the virtual
// clock while the run waits on time alone (sleeps, backoffs), so a run that sleeps
// for a week takes milliseconds. A run waiting for a signal, an answer or an
// approval returns with status "waiting"; act on it and call `run.resume()`.
import { randomUUID } from "node:crypto";
import { Client } from "./client.js";
import { LoomError } from "./errors.js";
import { Worker } from "./worker.js";

const FINISHED = ["completed", "failed", "cancelled", "rejected"];
// A run in one of these, or with a step waiting on someone, waits for a person or
// another system: driving it further changes nothing until someone acts.
const HALTED = ["paused", "suspended", "held", "waiting_for_approval"];
const quiet = { info() {}, warn() {}, error() {} };

export class TestEnv {
  constructor({ url, token = "dev", workerToken = "dev-worker", codec } = {}) {
    this.url = url ?? process.env.LOOM_DEV_URL ?? "http://127.0.0.1:7070";
    this.codec = codec;
    this.client = new Client({ url: this.url, token, codec });
    this.workerClient = new Client({ url: this.url, token: workerToken });
  }

  /**
   * Submit a run and drive it. `handlers` is a Worker handler map. `mocks` maps
   * journaled call keys to what the call returns instead of running: a value, a
   * function called each time the call would run (it may throw to fail the call),
   * or an Error to throw. Mocked calls are journaled like real ones. Other options
   * go to the submit body (priority, tags, ...); `timeoutMs` bounds the drive.
   */
  async run(workflow, version, input = null, handlers = {}, { mocks = {}, timeoutMs = 30_000, ...submit } = {}) {
    const commandId = `test-${randomUUID()}`;
    const { workflow_id: workflowId } = await this.client.submit({
      command_id: commandId, workflow, version, host_run_id: commandId, input, ...submit,
    });
    return new TestRun(this, workflowId, handlers, mocks).resume({ timeoutMs });
  }

  advanceTime(ms) { return this.client.advanceTime(ms); }
  injectFault(fault) { return this.client.injectFault(fault); }
  clearFaults() { return this.client.clearFaults(); }
}

export class TestRun {
  constructor(env, workflowId, handlers, mocks) {
    this.env = env;
    this.workflowId = workflowId;
    this.mocks = mocks;
    /** How many times each journaled call's code really ran (mocked calls: 0). */
    this.ran = {};
    this.snapshot = {};
    this.settled = false;
    this.time = true;
    this.worker = new Worker(env.workerClient, handlers, {
      name: `test-${randomUUID().slice(0, 8)}`, logger: quiet, codec: env.codec,
      hooks: { middleware: [(ctx, next) => this.#mocked(ctx, next)] },
    });
  }

  /** "completed", "failed", ... or "waiting" while it waits for someone. */
  get status() {
    const status = this.snapshot.status;
    return FINISHED.includes(status) ? status : (this.settled ? "waiting" : status);
  }

  /** A single step's output, or the completed steps' outputs by step ID. */
  get output() {
    const steps = this.snapshot.steps ?? [];
    if (steps.length === 1) return steps[0].output ?? null;
    return Object.fromEntries(steps.filter((s) => s.status === "completed").map((s) => [s.id, s.output ?? null]));
  }

  get questions() { return this.snapshot.questions ?? []; }

  step(stepId) { return (this.snapshot.steps ?? []).find((s) => s.id === stepId); }

  async journal(stepId) { return (await this.env.client.journal(this.workflowId, stepId)).entries; }

  async events() { return (await this.env.client.events(this.workflowId, { limit: 100 })).events; }

  async signal(stepId, signalName, value = null) {
    await this.env.client.signal(this.workflowId, { command_id: `test-${randomUUID()}`, step_id: stepId,
      signal_name: signalName, value });
    return this;
  }

  /** Answer the question the step asked (ctx.ask). */
  async answer(stepId, answer, { key } = {}) {
    await this.env.client.answer(this.workflowId, { command_id: `test-${randomUUID()}`, step_id: stepId,
      answer, ...(key ? { key } : {}) });
    return this;
  }

  /** Drive the run until it finishes or waits for someone; rejects on timeout. */
  async resume({ timeoutMs = 30_000 } = {}) {
    const deadline = Date.now() + timeoutMs;
    let idle = 0;
    this.settled = false;
    while (Date.now() < deadline) {
      const handled = await this.#work();
      this.snapshot = await this.env.client.getRun(this.workflowId);
      if (FINISHED.includes(this.snapshot.status)) return this;
      if (handled || await this.#skip()) {
        idle = 0;
        continue;
      }
      // Nothing to run and no timer due: once the run stays waiting on someone
      // for a moment, hand it back to the test.
      if (++idle >= 5 && this.#halted()) {
        this.settled = true;
        return this;
      }
      await new Promise((resolve) => setTimeout(resolve, 20));
    }
    throw new Error(`run ${this.workflowId} still ${this.snapshot.status} after ${timeoutMs} ms`);
  }

  #halted() {
    return HALTED.includes(this.snapshot.status)
      || (this.snapshot.steps ?? []).some((s) => String(s.status ?? "").startsWith("waiting"));
  }

  // Run the attempts of this run and of the child runs it started, and no other
  // run's (tests may share a dev server).
  async #work() {
    let handled = 0;
    let mine = null;
    const items = [];
    for await (const item of this.worker.discover({})) items.push(item);
    for (const item of items) {
      if (item.workflow_id !== this.workflowId) {
        mine ??= await this.#children();
        if (!mine.has(item.workflow_id)) continue;
      }
      if (await this.worker.handle(item)) handled += 1;
    }
    return handled;
  }

  // Runs this run started (spawns, children and continue-as-new), from its journals.
  async #children() {
    const found = new Set();
    const queue = [this.workflowId];
    while (queue.length) {
      const runId = queue.pop();
      try {
        for (const step of (await this.env.client.getRun(runId)).steps ?? []) {
          for (const entry of (await this.env.client.journal(runId, step.id)).entries ?? []) {
            const child = entry.result?.workflow_id ?? entry.result?.continued_as;
            if (["spawn", "continue"].includes(entry.kind) && child && !found.has(child)) {
              found.add(child);
              queue.push(child);
            }
          }
        }
      } catch (error) {
        if (!(error instanceof LoomError)) throw error;
      }
    }
    return found;
  }

  // Jump the dev server's clock while this run waits on time alone.
  async #skip() {
    if (!this.time) return false;
    try {
      return Boolean((await this.env.client.skipTime({ workflowId: this.workflowId })).skipped);
    } catch (error) {
      if (!(error instanceof LoomError)) throw error;
      this.time = false;
      return false;
    }
  }

  // Middleware: count real call executions and run mocks instead of the code.
  #mocked(ctx, next) {
    const step = ctx.step.bind(ctx);
    ctx.step = (key, effect, fn, options) => {
      this.ran[key] ??= 0;
      const call = key in this.mocks
        ? async () => {
          const mock = this.mocks[key];
          if (mock instanceof Error) throw mock;
          return typeof mock === "function" ? mock() : mock;
        }
        : async (info) => {
          this.ran[key] += 1;
          return fn(info);
        };
      return step(key, effect, call, options);
    };
    return next();
  }
}
