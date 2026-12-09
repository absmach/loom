// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Discover, claim and run remote attempts for registered JavaScript handlers.

import { LoomError, TransportError } from "./errors.js";
import { sleep } from "./client.js";
import { ContinueAsNew, Context, LOST, EffectUncertain, Failed, UnresolvedEffect, Yield, unreachable } from "./context.js";
import { plainCodec } from "./codec.js";

/** Return from a handler to attach a receipt to a completed result. */
export class Result {
  constructor(output = null, receiptRef = null) {
    this.output = output;
    this.receiptRef = receiptRef;
  }
}

/**
 * Runs handlers for { [operation]: { [version]: handler } } against one Loom service.
 *
 * Use a worker credential. Each claimed attempt runs `await handler(ctx)` while
 * its lease is renewed in the background. Return a JSON value (or a Result) to
 * complete, throw Failed for a definite failure; ctx.sleep, ctx.wait and ctx.join
 * end the attempt by yielding. Any other error is reported as `uncertain` with
 * reason `executor_failed`: for a journaled operation whose open entries are all
 * safe to repeat, Loom then starts a new attempt at once.
 *
 * options:
 *   name         Prefix of this worker's claim IDs (default "js").
 *   labels       Up to 16 string pairs, such as { gpu: "a100" }, matched against a
 *                step's placement.
 *   instance     Names this process for sticky definitions (default: name).
 *   buildId      This deployment's build (worker versioning): runs pinned to a build
 *                are claimed only by workers reporting it.
 *   concurrency  Attempts run at once (default 1).
 *   heartbeatMs  Longest lease renewal interval (default 10000). The worker renews at
 *                least every third of the lease Loom grants (`lease_ms`).
 *   logger       { info, warn, error } (default console).
 *   codec        Payload encryption (aesGcmCodec): step inputs and results, outputs,
 *                child inputs and stream data go to Loom encrypted; the attempt's
 *                input and recorded results are decrypted for the handler.
 *   hooks        Lifecycle hooks for every attempt (see runHandler):
 *                { onStart(ctx), onSuccess(ctx, output), onFailure(ctx, completion),
 *                  onWait(ctx, completion), onComplete(ctx, completion),
 *                  middleware: [async (ctx, next) => next()] }.
 */
export class Worker {
  constructor(client, handlers, { name = "js", labels = {}, instance, buildId, concurrency = 1, heartbeatMs = 10000, logger = console, hooks = {}, codec } = {}) {
    this.client = client;
    this.handlers = new Map();
    for (const [operation, versions] of Object.entries(handlers ?? {})) {
      for (const [version, handler] of Object.entries(versions)) {
        if (typeof handler !== "function") throw new TypeError(`handler for ${operation} ${version} is not a function`);
        this.handlers.set(key(operation, version), handler);
      }
    }
    if (this.handlers.size === 0) throw new TypeError("register at least one handler");
    if (!Number.isInteger(concurrency) || concurrency < 1) throw new TypeError("concurrency must be a positive integer");
    this.name = name;
    this.concurrency = concurrency;
    this.heartbeatMs = heartbeatMs;
    this.hooks = hooks;
    this.codec = codec ?? plainCodec;
    this.logger = logger;
    this.placement = {
      labels: Object.fromEntries(Object.entries(labels).map(([k, v]) => [String(k), String(v)])),
      worker_instance: instance ?? name,
      ...(buildId ? { build_id: String(buildId) } : {}),
    };
  }

  operations() {
    return [...this.handlers.keys()].sort().map((k) => {
      const [operation, version] = JSON.parse(k);
      return { operation, version };
    });
  }

  /**
   * Async iterator over every currently discoverable attempt for these operations.
   * With `waitMs`, an empty first page waits up to that long for an attempt to be
   * queued, and Loom answers the moment one is (no polling delay).
   */
  async *discover({ waitMs = 0, signal } = {}) {
    let after = null;
    for (;;) {
      const wait = !after && waitMs > 0 ? { wait_ms: waitMs } : {};
      const body = { operations: this.operations(), limit: 32, ...this.placement, ...wait, ...(after ? { after_id: after } : {}) };
      const options = wait.wait_ms ? { timeoutMs: waitMs + 5000, signal } : {};
      const page = await this.client.post("/v1/worker/discover", body, options);
      yield* page.attempts ?? [];
      if (page.scan_complete ?? true) return;
      if (!page.after_id) return;
      after = page.after_id;
    }
  }

  /** Handle every currently discoverable attempt, `concurrency` at a time; resolves with how many ran. */
  async runOnce({ waitMs = 0, signal } = {}) {
    const items = [];
    for await (const item of this.discover({ waitMs, signal })) items.push(item);
    let handled = 0;
    let next = 0;
    const lane = async () => {
      while (next < items.length) {
        const item = items[next++];
        try {
          if (await this.handle(item)) handled += 1;
        } catch (error) {
          this.logger.warn?.(`attempt ${item.attempt_id} failed to report: ${error.message}`);
        }
      }
    };
    await Promise.all(Array.from({ length: Math.min(this.concurrency, items.length) }, lane));
    return handled;
  }

  /**
   * Work until `signal` aborts. Idle discovery waits up to `waitMs` (default 5000)
   * for new attempts, which Loom hands over as soon as they are queued; a server
   * without waiting discovery is polled every `pollMs` instead. Errors are logged
   * and work continues.
   */
  async run({ signal, pollMs = 500, waitMs = 5000 } = {}) {
    let wait = waitMs;
    while (!signal?.aborted) {
      try {
        if ((await this.runOnce({ waitMs: wait, signal })) === 0 && !wait) await sleep(pollMs, signal);
      } catch (error) {
        if (signal?.aborted) return;
        if (wait && error instanceof LoomError && error.status === 422) {
          wait = 0; // An older server: poll instead.
          continue;
        }
        if (!(error instanceof LoomError || error instanceof TransportError)) throw error;
        this.logger.warn?.(`discovery failed: ${error.message}`);
        await sleep(pollMs, signal);
      }
    }
  }

  /** Claim, run and complete one discovered attempt; resolves false if it was not ours to run. */
  async handle(item) {
    const identity = { workflow_id: item.workflow_id, attempt_id: item.attempt_id, claim_id: `${this.name}-${item.attempt_id}` };
    let claim;
    const asked = performance.now();
    try {
      claim = await this.client.post("/v1/worker/claim", { ...identity, ...this.placement });
      await this.client.post("/v1/worker/start", identity);
    } catch (error) {
      // Another worker owns it, the lease passed, placement changed, or authority changed.
      if (!(error instanceof LoomError)) throw error;
      this.logger.info?.(`skipping ${item.attempt_id}: ${error.code}`);
      return false;
    }
    const envelope = claim.envelope;
    const handler = this.handlers.get(key(envelope.operation, envelope.operation_version));
    if (!handler) return false;
    const ctx = await contextFor(this.client, identity, envelope, this.codec);
    ctx.leaseUntil = asked + (claim.lease_ms ?? 30000);
    this.#active.set(identity.attempt_id, { identity, ctx });
    // Poll for queries only once the step registers a handler (ctx.onQuery).
    ctx.onQueryHandler = () => this.#pollQueries();
    const stop = new AbortController();
    this.#heartbeat(identity, ctx, stop.signal, renewEvery(this.heartbeatMs, claim.lease_ms));
    let completion;
    try {
      completion = await runHandler(handler, ctx, this.logger, this.hooks);
    } finally {
      stop.abort();
      this.#active.delete(identity.attempt_id);
    }
    if (ctx.lost) {
      // Another attempt carries the step on; this one's report would be stale.
      this.logger.info?.(`abandoning ${identity.attempt_id}: Loom says it is no longer this worker's`);
      return true;
    }
    await ctx.post("/v1/worker/complete", { ...identity, ...completion });
    return true;
  }

  #active = new Map();
  #querying = false;

  // While attempts run, long-poll Loom for queries to them and answer each with
  // the handler the step registered (ctx.onQuery). Stops when none run.
  async #pollQueries() {
    if (this.#querying) return;
    this.#querying = true;
    try {
      for (;;) {
        const attempts = [...this.#active.values()].filter((a) => a.ctx.queryHandlers.size > 0).map((a) => a.identity);
        if (attempts.length === 0) return;
        let reply;
        try {
          reply = await this.client.post("/v1/worker/queries", { attempts, wait_ms: 5000 });
        } catch (error) {
          // A server without queries; otherwise retry shortly.
          if (error instanceof LoomError && error.status === 404) return;
          await sleep(1000);
          continue;
        }
        for (const query of reply?.queries ?? []) this.#answer(query);
      }
    } finally {
      this.#querying = false;
    }
  }

  async #answer(query) {
    const active = this.#active.get(query.attempt_id);
    if (!active) return;
    const { identity, ctx } = active;
    const body = { ...identity, query_id: query.query_id };
    const handler = ctx.queryHandlers.get(query.name);
    try {
      if (!handler) body.error = "unknown_query";
      else body.result = await ctx.codec.encode((await handler(await ctx.codec.decode(query.args ?? null))) ?? null);
    } catch (error) {
      this.logger.warn?.(`query ${query.name} failed for ${identity.attempt_id}: ${error.message}`);
      body.error = "query_failed";
    }
    try {
      await this.client.post("/v1/worker/query_answer", body);
    } catch (error) {
      this.logger.warn?.(`query answer failed for ${identity.attempt_id}: ${error.message}`);
    }
  }

  async #heartbeat(identity, ctx, stop, every) {
    let sequence = 1;
    let wait = every;
    for (;;) {
      await sleep(wait, stop);
      if (stop.aborted) return;
      const asked = performance.now();
      try {
        const reply = await this.client.post("/v1/worker/heartbeat", { ...identity, sequence });
        sequence += 1;
        wait = every;
        if (reply?.cancel_requested) ctx.controller.abort("cancel_requested");
        else ctx.leaseUntil = asked + (reply?.lease_ms ?? 30000);
      } catch (error) {
        if (stop.aborted) return; // The attempt is being reported, or was.
        if (unreachable(error) && performance.now() < ctx.leaseUntil) {
          wait = 200; // The same renewal again, while the lease holds.
          continue;
        }
        this.logger.warn?.(`heartbeat failed for ${identity.attempt_id}: ${error.message}`);
        if (LOST.includes(error?.code)) ctx.lost = true;
        ctx.controller.abort("lease_lost");
        return;
      }
    }
  }
}

/**
 * Run a handler for one attempt and map its result to a completion body: a value or
 * Result completes, Failed fails, a pause yields, anything else is uncertain.
 * Shared by Worker and createPushHandler.
 *
 * Hooks run on every attempt, so a step that pauses and resumes starts again with
 * onStart (ctx.generation tells attempts apart). onStart and middleware run before
 * the handler and fail the attempt like it when they throw. onSuccess, onFailure
 * (failed or uncertain), onWait (yielded) and then onComplete see the outcome being
 * reported; their errors are logged only. They describe this attempt: the run's
 * own on_failure handler covers a run that finally fails.
 */
export async function runHandler(handler, ctx, logger = console, hooks = {}) {
  // Middleware wraps onStart and the handler: (ctx, next) => next(), outermost first.
  const inner = async () => {
    await hooks.onStart?.(ctx);
    return handler(ctx);
  };
  const run = (hooks.middleware ?? []).reduceRight((next, middleware) => () => middleware(ctx, next), inner);
  const completion = await settle(run, ctx, logger);
  await after(hooks, ctx, completion, logger);
  // Encrypt what the handler returned; Loom's own reasons stay readable to it.
  if (completion[USER] && ctx.codec) completion.output = await ctx.codec.encode(completion.output);
  delete completion[USER];
  return completion;
}

const USER = Symbol("user output");

/** A Context whose envelope input is decrypted with `codec`. Shared with createPushHandler. */
export async function contextFor(client, identity, envelope, codec = plainCodec) {
  const ctx = new Context(client, identity, { ...envelope, input: await codec.decode(envelope.input ?? {}) });
  ctx.codec = codec;
  return ctx;
}

// The attempt's outcome is settled before these run: an error here is logged only.
async function after(hooks, ctx, completion, logger) {
  try {
    if (completion.outcome === "completed") await hooks.onSuccess?.(ctx, completion.output);
    else if (completion.outcome === "yielded") await hooks.onWait?.(ctx, completion);
    else await hooks.onFailure?.(ctx, completion);
    await hooks.onComplete?.(ctx, completion);
  } catch (error) {
    logger.warn?.(`lifecycle hook failed for ${ctx.attemptId}: ${error?.message ?? error}`);
  }
}

/** Renew at the configured interval, but at least three times per granted lease. */
export function renewEvery(heartbeatMs, leaseMs) {
  return Number.isFinite(leaseMs) && leaseMs > 0 ? Math.max(250, Math.min(heartbeatMs, Math.floor(leaseMs / 3))) : heartbeatMs;
}

async function settle(run, ctx, logger) {
  const receipt = `loom-js:${ctx.attemptId}`;
  let value;
  try {
    value = await run();
  } catch (error) {
    if (error instanceof Yield || ctx.yielded !== null) return yielded(ctx.yielded ?? error.key);
    if (error instanceof ContinueAsNew) {
      return { outcome: "completed", output: { continued_as: error.workflowId }, receipt_ref: `loom:continue:${error.workflowId}` };
    }
    // The code did not handle a call that may have taken effect: a definite,
    // non-retryable failure; another attempt would meet the same uncertainty.
    if (error instanceof EffectUncertain) {
      return { outcome: "failed", output: { ...error.result, key: error.key }, receipt_ref: receipt, retryable: false };
    }
    if (error instanceof UnresolvedEffect) {
      return { outcome: "uncertain", output: { reason: "unresolved_effect", key: error.key }, receipt_ref: receipt };
    }
    if (error instanceof Failed) {
      return {
        [USER]: true,
        outcome: "failed",
        output: error.output ?? null,
        receipt_ref: receipt,
        ...(error.retryable === undefined ? {} : { retryable: error.retryable }),
        ...(error.retryAfterMs === undefined ? {} : { retry_after_ms: error.retryAfterMs }),
      };
    }
    logger.error?.(`handler threw for ${ctx.attemptId}:`, error);
    return { outcome: "uncertain", output: { reason: "executor_failed" }, receipt_ref: receipt };
  }
  // A handler that caught the Yield and returned still ends the attempt as yielded.
  if (ctx.yielded !== null) return yielded(ctx.yielded);
  if (value instanceof Result) return { [USER]: true, outcome: "completed", output: value.output ?? null, receipt_ref: value.receiptRef || receipt };
  return { [USER]: true, outcome: "completed", output: value ?? null, receipt_ref: receipt };
}

const key = (operation, version) => JSON.stringify([operation, version]);
const yielded = (at) => ({ outcome: "yielded", output: null, receipt_ref: `loom:yield:${at}` });
