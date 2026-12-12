// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// The journal API a handler uses inside one claimed attempt.
import { plainCodec } from "./codec.js";
import { LoomError, TransportError } from "./errors.js";

/** Codes that mean an attempt is no longer this worker's to finish. */
export const LOST = Object.freeze(["lease_expired", "attempt_not_running"]);

/** Loom did not answer, or something before it did: it may be restarting. */
export const unreachable = (error) => error instanceof TransportError || (error instanceof LoomError && [502, 503, 504].includes(error.status));

const RETRY = Symbol("retry");

// The least a failed call's error asks to wait, in ms, or null: its retryAfterMs,
// else the Retry-After header of the HTTP response it carries.
function retryAfterMs(error) {
  try {
    const asked = error?.retryAfterMs ?? headerMs(error?.responseHeaders ?? error?.response?.headers ?? error?.headers);
    return typeof asked === "number" && asked > 0 ? Math.ceil(Math.min(asked, 86_400_000)) : null;
  } catch {
    return null; // any library's error object: what it says is only a hint
  }
}

function headerMs(headers) {
  if (!headers) return null;
  const get = (name) => (typeof headers.get === "function" ? headers.get(name)
    : Object.entries(headers).find(([key]) => key.toLowerCase() === name)?.[1]);
  const exact = get("retry-after-ms");
  if (exact) return Number(exact);
  const value = get("retry-after");
  if (!value) return null;
  return Number.isNaN(Number(value)) ? Date.parse(value) - Date.now() : Number(value) * 1000;
}

export const EFFECTS = Object.freeze(["read_only", "billable", "idempotent_mutation", "uncertain_mutation"]);

/**
 * Thrown by sleep, wait and join the first time they are called. It ends the
 * attempt; the worker reports it as `yielded` and Loom resumes the step with a new
 * attempt later. Rethrow it from any catch block (`if (isYield(e)) throw e`). If a
 * handler swallows it anyway, the attempt still ends as yielded: the context
 * remembers the pause and refuses further journal calls.
 */
export class Yield extends Error {
  constructor(key) {
    super(`step paused at ${key}`);
    this.name = "Yield";
    this.key = key;
  }
}

export const isYield = (error) => error instanceof Yield;

/**
 * Throw from a handler to report a definite failure. `retryable: false` makes it
 * final even under a step retry policy; `retryAfterMs` asks Loom to wait at least
 * that long before a retry. Thrown inside a step with a `retry` policy, it sets that
 * call's wait instead.
 */
export class Failed extends Error {
  constructor(output = null, { retryable, retryAfterMs } = {}) {
    super(typeof output?.reason === "string" ? output.reason : "handler failed");
    this.name = "Failed";
    this.output = output;
    this.retryable = retryable;
    this.retryAfterMs = retryAfterMs;
  }
}

const OPERATORS = { equals: "equals", notEquals: "not_equals", in: "in", notIn: "not_in", gt: "gt", gte: "gte",
  lt: "lt", lte: "lte", exists: "exists", contains: "contains", startsWith: "starts_with" };

// A payload condition in the wire form: the path and its one operator, or an
// `anyOf` / `allOf` group of conditions (`any_of` / `all_of` on the wire).
function condition(c) {
  const groups = Object.keys(c).filter((k) => ["anyOf", "allOf", "any_of", "all_of"].includes(k));
  if (groups.length === 1 && Object.keys(c).length === 1) {
    const members = c[groups[0]];
    if (!Array.isArray(members)) throw new TypeError(`${groups[0]} takes a list of conditions`);
    return { [groups[0].startsWith("any") ? "any_of" : "all_of"]: members.map(condition) };
  }
  const { path, ...rest } = c;
  const ops = Object.keys(rest).filter((k) => k in OPERATORS || Object.values(OPERATORS).includes(k));
  if (ops.length !== 1) throw new TypeError(`a condition needs exactly one operator, got ${JSON.stringify(Object.keys(rest))}`);
  const op = OPERATORS[ops[0]] ?? ops[0];
  return { path, [op]: rest[ops[0]] ?? null };
}

/** A journaled step recorded a failure; `result` is what the step recorded. */
export class StepError extends Error {
  constructor(key, result) {
    super(`step ${key} failed: ${JSON.stringify(result)}`);
    this.name = "StepError";
    this.key = key;
    this.result = result;
  }
}

/**
 * A call that may or may not have taken effect: a lost attempt left it open and its
 * reconcile check could not tell. Loom never repeats it on its own; it records the
 * call as `uncertain` and raises this now and on every later attempt, so the code
 * (or, through the AI adapters, the model) decides: look the effect up, ask the user,
 * or repeat it under a new key. `result` is
 * `{ reason: "outcome_unknown", idempotency_key }`. Uncaught, it fails the step
 * (not retryable). Raised when the operation's `on_unresolved` is `surface`, the
 * default.
 */
export class EffectUncertain extends StepError {
  constructor(key, result) {
    super(key, result);
    this.message = `step ${key} may or may not have taken effect`;
    this.name = "EffectUncertain";
    this.idempotencyKey = result?.idempotency_key ?? null;
  }
}

/**
 * An uncertain effect a lost attempt left open that the step's reconcile check could
 * not settle. The attempt ends `uncertain` with reason `unresolved_effect`, and the
 * operation's recovery policy decides: suspend for a person or fail the step.
 */
export class UnresolvedEffect extends Error {
  constructor(key) {
    super(`could not tell whether step ${key} took effect`);
    this.name = "UnresolvedEffect";
    this.key = key;
  }
}

/** Thrown by continueAsNew to end the handler; the step completes with `continued_as`. */
export class ContinueAsNew extends Error {
  constructor(workflowId) {
    super(`continued as ${workflowId}`);
    this.name = "ContinueAsNew";
    this.workflowId = workflowId;
  }
}

/** Throw inside a step function to record a definite failure with `result`. */
export class StepFailure extends Error {
  constructor(result = null) {
    super("step failure");
    this.name = "StepFailure";
    this.result = result;
  }
}

/** One claimed attempt. Created by the worker and passed to the handler. */
export class Context {
  constructor(client, identity, envelope) {
    this.client = client;
    this.identity = identity;
    this.envelope = envelope;
    this.controller = new AbortController();
    this.yielded = null;
    // Payload encryption (aesGcmCodec); set by Worker and createPushHandler.
    this.codec = plainCodec;
    // Set by createPushHandler: ends the attempt before a new step when time runs short.
    this.beforeStep = null;
    this.queryHandlers = new Map();
    // Loom said this attempt is no longer this worker's (its lease expired, or it
    // was replaced): the worker abandons it without reporting, as if it had died.
    this.lost = false;
    // Until when (performance.now) this attempt is surely still this worker's. The
    // worker sets it; requests keep trying to reach a restarting Loom until then.
    this.leaseUntil = 0;
  }

  /** @internal Send a worker request for this attempt. */
  async post(path, body) {
    for (;;) {
      try {
        return await this.client.post(path, body);
      } catch (error) {
        if (unreachable(error) && performance.now() < this.leaseUntil) {
          await new Promise((resolve) => setTimeout(resolve, 200));
          continue;
        }
        if (LOST.includes(error?.code)) {
          this.lost = true;
          this.controller.abort("lease_lost");
        }
        throw error;
      }
    }
  }

  /**
   * Answer queries named `name` while this attempt runs: `fn(args)` returns JSON
   * (or a promise of it) read from the step's live state, such as its progress.
   * Callers ask with `client.query(runId, name, args)`; nothing is recorded. Only
   * remote workers answer queries (not push functions).
   */
  onQuery(name, fn) {
    if (typeof fn !== "function") throw new TypeError("onQuery needs a function");
    this.queryHandlers.set(name, fn);
    this.onQueryHandler?.();
  }

  /** Milliseconds left before this invocation's deadline (push), or Infinity. */
  get remainingMs() {
    return this.deadlineUnixMs ? this.deadlineUnixMs - Date.now() : Infinity;
  }

  /** Aborted when Loom requests cancellation or the lease can no longer be renewed. */
  get signal() {
    return this.controller.signal;
  }

  /** The step input: { workflow, step, dependencies }. */
  get input() {
    return this.envelope.input ?? {};
  }

  get workflowInput() {
    return this.input.workflow;
  }

  get attemptId() {
    return this.identity.attempt_id;
  }

  /**
   * The schedule slot this run serves, or null: { schedule_id, occurrence_id, kind
   * ("scheduled", "manual" or "backfill"), scheduled_for_unix_ms }.
   */
  get schedule() {
    return this.envelope.schedule ?? null;
  }

  get generation() {
    return this.envelope.generation ?? 1;
  }

  // With a codec (payload encryption), values go to Loom encrypted and come back
  // decrypted; Loom compares a step's input across attempts, so encryption is
  // deterministic.
  async #begin(fields) {
    if (this.yielded !== null) throw new Yield(this.yielded);
    const body = "input" in fields ? { ...fields, input: await this.codec.encode(fields.input) } : fields;
    const reply = await this.post("/v1/worker/journal_begin", { ...this.identity, ...body });
    return reply && "result" in reply ? { ...reply, result: await this.codec.decode(reply.result) } : reply;
  }

  // Returns the result as Loom recorded it, which is what a later attempt reads
  // back, so the first run and a replay see the same value: object keys in Loom's
  // order, no undefined fields, dates as strings. A server before 0.5 does not
  // send it back; then the value given is returned.
  async #commit(key, outcome, result) {
    const reply = await this.post("/v1/worker/journal_commit",
      { ...this.identity, key, outcome, result: await this.codec.encode(result ?? null) });
    const recorded = reply && "result" in reply ? await this.codec.decode(reply.result) : (result ?? null);
    // A completed result the call's outputSchema refused is recorded as its failure.
    if (outcome === "completed" && reply?.state === "failed") throw new StepError(key, recorded);
    return recorded;
  }

  /**
   * Run `fn` once for this step, or return its recorded result. `fn` may be async
   * and returns the JSON result; it receives `{ idempotencyKey }`, stable across
   * attempts, for APIs that deduplicate. Throw StepFailure(result) inside it to record a
   * failure; step then rejects with StepError now and on later attempts. Any other
   * error leaves the entry open and propagates; Loom decides recovery from `effect`
   * and the operation's recovery policy (read_only, idempotent_mutation and, by
   * default, billable entries run again on a new attempt; an open uncertain_mutation
   * entry goes to the next attempt, whose `reconcile` settles it). `reconcile({
   * idempotencyKey })` answers `{ completed: result }`, `{ failed: result }`,
   * `{ notStarted: true }` (the call runs now) or null when it cannot tell; then step
   * rejects with EffectUncertain (by default) instead of repeating the call.
   *
   * `cache: { ttlMs, name? }` (1 s to 30 days) returns a result any run in the same
   * scope recorded for the same input within ttlMs without calling fn, and stores
   * this one for later runs: for read_only and billable calls, such as model calls
   * with identical prompts.
   *
   * `circuitBreaker: name` guards the call with the instance's circuit breaker:
   * while it is open fn does not run. This waits in the worker up to `waitMs`
   * (default 10,000, at most 60,000) for it to let the call through; a longer
   * wait pauses the step without holding this worker (like sleep), and it resumes
   * and asks again. An error thrown from fn counts as a failure of the dependency;
   * a StepFailure is the code's own decision and does not.
   *
   * `compensate: { operation, version, input? }` registers this call's undo (a saga
   * step): if the run ends failed, cancelled or rejected after the call completed
   * (or with its outcome uncertain), a compensation run calls that operation,
   * newest undo first, with step input { workflow_id, step_id, call, status,
   * input, output, run_input }.
   * outputSchema (the input_schema subset of JSON Schema) checks the completed
   * result when it is recorded: one that does not satisfy it is recorded as the
   * call's failure and step rejects with StepError({ reason: "output_schema_mismatch",
   * path, error, output }); a later attempt runs the call again.
   *
   * `retry: { maxAttempts, initialDelayMs = 1000, backoffFactor = 2,
   * maxDelayMs = 60000 }` gives this call its own retries: when fn throws, Loom
   * lets it run again up to maxAttempts tries in all, waiting initialDelayMs and
   * then backoffFactor times longer each time (at most maxDelayMs). Waits up
   * to `waitMs` happen here; longer ones pause the step without holding this
   * worker. The step's other calls are not repeated and its attempts are not used
   * up. When no tries are left the call is recorded failed and step rejects with
   * StepError({ reason: "retries_exhausted", tries, error: { type, message } }),
   * which the code may catch. A StepFailure is not retried. Not for
   * uncertain_mutation. A provider's "try again in N seconds" is respected: the wait
   * is never shorter than the error's `retryAfterMs` (throw new Failed(output, {
   * retryAfterMs })), or the Retry-After header of the HTTP response the error carries
   * (`responseHeaders`, `response.headers` or `headers`, as in the AI SDK, axios and
   * the model providers' libraries).
   */
  async step(key, effect, fn, { input, reconcile, cache, circuitBreaker, waitMs = 10_000, compensate, outputSchema, retry } = {}) {
    if (!EFFECTS.includes(effect)) throw new TypeError(`unknown effect ${JSON.stringify(effect)}`);
    if (this.beforeStep) await this.beforeStep(key);
    const fields = { key, effect, input: input ?? null };
    if (cache) fields.cache = { ttl_ms: cache.ttlMs ?? cache.ttl_ms, ...(cache.name ? { name: cache.name } : {}) };
    if (outputSchema) fields.output_schema = outputSchema;
    if (compensate) {
      fields.compensate = {
        operation: compensate.operation,
        operation_version: compensate.version ?? compensate.operation_version,
        input: compensate.input ?? null,
      };
    }
    if (retry) {
      fields.retry = { max_attempts: retry.maxAttempts ?? retry.max_attempts };
      for (const [camel, snake] of [["initialDelayMs", "initial_delay_ms"],
        ["backoffFactor", "backoff_factor"], ["maxDelayMs", "max_delay_ms"]]) {
        const value = retry[camel] ?? retry[snake];
        if (value !== undefined) fields.retry[snake] = value;
      }
      fields.wait_ms = waitMs;
    }
    for (;;) {
      const outcome = await this.#try(key, fields, fn, reconcile, circuitBreaker, waitMs, retry);
      if (outcome !== RETRY) return outcome;
    }
  }

  // One try of a call: its result, or RETRY when it raised and Loom lets it run again.
  async #try(key, fields, fn, reconcile, circuitBreaker, waitMs, retry) {
    let reply = circuitBreaker ? await this.#guarded(fields, circuitBreaker, waitMs) : await this.#begin(fields);
    // A call between tries whose backoff has not passed yet.
    while (reply.state === "retry") {
      await this.#delay(reply.retry_after_ms);
      reply = await this.#begin(fields);
    }
    if (reply.state === "yield") {
      // The run is paused: the call does not run and the attempt ends.
      this.yielded = key;
      throw new Yield(key);
    }
    if (reply.state === "completed") return reply.result ?? null;
    if (reply.state === "failed") throw new StepError(key, reply.result ?? null);
    if (reply.state === "uncertain") throw new EffectUncertain(key, reply.result ?? null);
    if (reply.state === "unknown") {
      // A lost attempt left this uncertain effect open: ask the reconcile check.
      const answer = reconcile ? await reconcile({ idempotencyKey: reply.idempotency_key ?? null }) : null;
      if (answer && "completed" in answer) {
        return this.#commit(key, "completed", answer.completed);
      }
      if (answer && "failed" in answer) {
        throw new StepError(key, await this.#commit(key, "failed", answer.failed));
      }
      if (!answer?.notStarted) {
        if (reply.on_unresolved !== "surface") throw new UnresolvedEffect(key);
        const unknown = { reason: "outcome_unknown", idempotency_key: reply.idempotency_key ?? null };
        throw new EffectUncertain(key, await this.#commit(key, "uncertain", unknown));
      }
    }
    let result;
    try {
      // The key is the same for every attempt of this entry: pass it to APIs that
      // deduplicate, so a call repeated after a lost worker has no second effect.
      result = await fn({ idempotencyKey: reply.idempotency_key ?? null });
    } catch (error) {
      if (error instanceof StepFailure) {
        throw new StepError(key, await this.#commit(key, "failed", error.result));
      }
      if (!retry || isYield(error) || this.signal?.aborted) throw error;
      return this.#retry(key, error);
    }
    return this.#commit(key, "completed", result);
  }

  // Report that the call threw: wait out its backoff here, end the attempt for a
  // long one, or reject with StepError when no tries are left.
  async #retry(key, error) {
    const described = { type: error?.name ?? typeof error, message: String(error?.message ?? error).slice(0, 2000) };
    const asked = retryAfterMs(error);
    const reply = await this.post("/v1/worker/journal_commit",
      { ...this.identity, key, outcome: "retry", result: await this.codec.encode(described),
        ...(asked === null ? {} : { retry_after_ms: asked }) });
    if (reply.state === "retry") {
      await this.#delay(reply.retry_after_ms);
      return RETRY;
    }
    if (reply.state === "yield") {
      this.yielded = key;
      throw new Yield(key);
    }
    throw new StepError(key, await this.codec.decode(reply.result ?? null));
  }

  // An open circuit breaker answers `retry` (wait here, then ask again within
  // waitMs) or `yield` (end the attempt; the step resumes and asks again).
  async #guarded(fields, breaker, waitMs) {
    const until = Date.now() + waitMs;
    for (;;) {
      const wait = Math.max(0, Math.min(60_000, until - Date.now()));
      const reply = await this.#pause({ ...fields, circuit_breaker: breaker, wait_ms: wait });
      if (reply.state !== "retry") return reply;
      await this.#delay(reply.retry_after_ms);
    }
  }

  #delay(ms) {
    return new Promise((resolve, reject) => {
      if (this.signal?.aborted) return reject(this.signal.reason);
      const timer = setTimeout(resolve, ms);
      this.signal?.addEventListener("abort", () => { clearTimeout(timer); reject(this.signal.reason); }, { once: true });
    });
  }

  /**
   * Append `data` (JSON) to the run's output stream; resolves with its sequence.
   * Batch tokens (for example every 100 ms) rather than emitting each one.
   */
  async emit(channel, data) {
    const reply = await this.post("/v1/worker/stream_emit",
      { ...this.identity, channel, data: await this.codec.encode(data ?? null) });
    return reply.sequence;
  }

  /**
   * Pause the step until `until` (a Date or Unix milliseconds) without holding this
   * worker. The duration is fixed when the sleep is first recorded.
   */
  async sleepUntil(key, until) {
    const at = until instanceof Date ? until.getTime() : Number(until);
    await this.#pause({ key, kind: "sleep", until_unix_ms: Math.floor(at) });
  }

  /**
   * Update the run's metadata: a small JSON object (progress, phase, counters) that
   * clients read with the run while it works. The last write wins and nothing is
   * journaled, so a step that runs again writes again. `updates` is
   * [{ op: "set", key, value } | { op: "delete", key }], applied in order, atomically.
   */
  async updateMetadata(updates) {
    const reply = await this.post("/v1/worker/metadata", { ...this.identity, updates });
    return reply?.metadata ?? null;
  }

  /** Set one metadata key; see updateMetadata. */
  setMetadata(key, value) {
    return this.updateMetadata([{ op: "set", key, value: value ?? null }]);
  }

  /**
   * Record a structured log line in the run's output stream (channel "log"), where
   * stream readers and the dashboard follow it. Fields must be JSON.
   */
  async log(level, message, fields = {}) {
    return this.emit("log", { level, message: String(message), fields, at_unix_ms: Date.now() });
  }

  /**
   * Take `units` (default 1) from the instance's shared rate limiter `limiter`
   * before a call, such as a model request counted in tokens. `limitKey` selects
   * the limiter's bucket (a user, an API key); omitted, the shared one. If the
   * units are not there, this waits in the worker up to `waitMs` (default 10,000,
   * at most 60,000) for them; a longer wait pauses the step without holding this
   * worker (like sleep), and it resumes and asks again once they will have
   * refilled. Resolves { units, remaining }. Later attempts get the recorded grant
   * back without taking units again, so journal the guarded call after it.
   */
  async rateLimit(key, limiter, { units = 1, limitKey, waitMs = 10_000 } = {}) {
    const until = Date.now() + waitMs;
    for (;;) {
      const wait = Math.max(0, Math.min(60_000, until - Date.now()));
      const fields = { key, kind: "rate_limit", limiter, units, wait_ms: wait };
      if (limitKey !== undefined && limitKey !== null) fields.limit_key = String(limitKey);
      const reply = await this.#pause(fields);
      if (reply.state !== "retry") return reply.result;
      await new Promise((resolve, reject) => {
        const timer = setTimeout(resolve, reply.retry_after_ms);
        this.signal.addEventListener("abort", () => { clearTimeout(timer); reject(this.signal.reason); }, { once: true });
      });
    }
  }

  /**
   * Correct the rateLimit recorded under `acquiredKey` by the units actually used
   * (for example a model response's total tokens after an estimate): the
   * difference is refunded to its bucket or charged, once. Recorded under `key`
   * (default `${acquiredKey}:settle`), so a later attempt does not settle again.
   * Resolves { delta }.
   */
  async settleRateLimit(acquiredKey, usedUnits, { key = `${acquiredKey}:settle` } = {}) {
    const reply = await this.#begin({ key, kind: "rate_limit_settle", acquired_key: acquiredKey, units: usedUnits });
    return reply.result;
  }

  /**
   * Score this run's result, recorded under `key` so later attempts do not score
   * it again: `name` (such as "quality"), a number `value`, optional `comment`.
   * It counts in the run's `scores`, its workflow's averages and a ramp judging
   * this score. Resolves { recorded: true }.
   */
  async score(key, name, value, { comment } = {}) {
    const fields = { key, kind: "score", name, value };
    if (comment !== undefined && comment !== null) fields.comment = comment;
    return (await this.#begin(fields)).result;
  }

  /**
   * Read `memoryKey` of the durable memory `store` (keyed JSON state in the run's
   * scope that outlives runs), recorded under `key`: later attempts get the same
   * answer. Resolves { value, revision } (revision 0: absent, value null).
   */
  async getMemory(key, store, memoryKey) {
    const reply = await this.#begin({ key, kind: "memory_get", store, memory_key: memoryKey });
    return reply.result;
  }

  /**
   * Write `value` to `memoryKey` of the durable memory `store`, once: a later
   * attempt gets the recorded result instead of writing again. With
   * `expectedRevision` (0: the key must not exist) a mismatch is not an error but
   * { written: false, revision: current }; otherwise { written: true, revision }.
   */
  async putMemory(key, store, memoryKey, value, { expectedRevision, ttlMs } = {}) {
    const fields = { key, kind: "memory_put", store, memory_key: memoryKey, value: await this.codec.encode(value ?? null) };
    if (expectedRevision !== undefined && expectedRevision !== null) fields.expected_revision = expectedRevision;
    if (ttlMs !== undefined && ttlMs !== null) fields.ttl_ms = ttlMs;
    return (await this.#begin(fields)).result;
  }

  /**
   * List keys of the durable memory `store`, recorded under `key`: those starting
   * with `prefix`, after the `after` cursor, at most `limit` (20, up to 100), with
   * values within 64 KiB. Resolves { entries: [{ key, value, revision,
   * updated_at_unix_ms, expires_at_unix_ms }], next } (next: null at the end).
   */
  async listMemory(key, store, { prefix = "", after = "", limit = 20 } = {}) {
    const reply = await this.#begin({ key, kind: "memory_list", store, prefix, after, limit });
    return reply.result;
  }

  /** Delete `memoryKey` of the durable memory `store`, once. Resolves { deleted, revision }. */
  async deleteMemory(key, store, memoryKey, { expectedRevision } = {}) {
    const fields = { key, kind: "memory_delete", store, memory_key: memoryKey };
    if (expectedRevision !== undefined && expectedRevision !== null) fields.expected_revision = expectedRevision;
    return (await this.#begin(fields)).result;
  }

  /**
   * Read-modify-write `memoryKey` of the durable memory `store`: `fn` gets the
   * current value (null when absent) and returns the new one, written only if
   * nothing else wrote the key in between; otherwise it reads again and calls `fn`
   * again, up to `maxTries` (10). Entries are recorded under `${key}:get:<n>` and
   * `${key}:put:<n>`, so `fn` must be deterministic. Resolves { value, revision }.
   */
  async updateMemory(key, store, memoryKey, fn, { maxTries = 10 } = {}) {
    for (let n = 0; n < maxTries; n++) {
      const { value, revision } = await this.getMemory(`${key}:get:${n}`, store, memoryKey);
      const next = await fn(value);
      const put = await this.putMemory(`${key}:put:${n}`, store, memoryKey, next, { expectedRevision: revision });
      if (put.written) return { value: next ?? null, revision: put.revision };
    }
    throw new Error(`memory_update_conflict: ${store}/${memoryKey} kept changing`);
  }

  /** Pause the step for `durationMs` without holding this worker. */
  async sleep(key, durationMs) {
    await this.#pause({ key, kind: "sleep", duration_ms: durationMs });
  }

  /**
   * Receive the next message sent to this run (client.sendMessage), in send order:
   * { message_id, sequence, value, sent_at_unix_ms }. If none is queued, the step
   * waits up to `timeoutMs` without holding this worker and resolves null on
   * timeout; with timeoutMs 0 it resolves null at once (check for steering input
   * between model turns). Use a new key for each receive, e.g. `msg-${turn}`.
   */
  async receive(key, { timeoutMs }) {
    const reply = await this.#pause({ key, kind: "receive", timeout_ms: timeoutMs });
    return reply.result ?? null;
  }

  /**
   * Wait for a named signal. Resolves with { signalled: true, value } or { signalled: false, value: null }.
   * With `schema` (the input_schema subset of JSON Schema), Loom refuses a signal whose
   * value does not satisfy it (signal_schema_mismatch) and the step keeps waiting.
   */
  async wait(key, signalName, timeoutMs, { schema } = {}) {
    const fields = { key, kind: "wait", signal_name: signalName, timeout_ms: timeoutMs };
    if (schema !== undefined) fields.signal_schema = schema;
    const reply = await this.#pause(fields);
    if (reply.wait_outcome === "timed_out") return { signalled: false, value: null };
    return { signalled: true, value: reply.result ?? null };
  }

  /**
   * Ask a person a question and wait for the answer, given with Loom.answer or
   * POST /v1/runs/:run/answers. `question` is any JSON shown to whoever answers
   * (the run's `questions` lists it); an `answerSchema` is checked by Loom before
   * an answer is accepted. Resolves { answered: true, answer } or, after
   * `timeoutMs` (default 7 days), { answered: false, answer: null }. Questions and
   * answers are not encrypted by a payload codec: people read them, Loom checks them.
   */
  async ask(key, question, { answerSchema, timeoutMs = 604800000 } = {}) {
    const fields = { key, kind: "ask", question, timeout_ms: timeoutMs };
    if (answerSchema !== undefined) fields.answer_schema = answerSchema;
    const reply = await this.#pause(fields);
    if (reply.wait_outcome === "timed_out") return { answered: false, answer: null };
    return { answered: true, answer: reply.result ?? null };
  }

  /**
   * Whether this step runs code patched under `changeId`, to change code while
   * runs are in flight. True the first time a step reaches it, unless an earlier
   * attempt already went past this point without the marker (then false, so that
   * run keeps its old calls). Recorded: later attempts take the same branch.
   */
  async patched(changeId) {
    const reply = await this.#begin({ key: `patch:${changeId}`, kind: "patch" });
    return reply.result === true;
  }

  /**
   * Create a waitpoint token for this step's signal `signalName`, to hand to an
   * external system or a person. A POST of `{"value": ...}` to `url` (no Loom
   * credential) delivers that value as the signal, once; then `wait(key, signalName, timeoutMs)` for it. Keep the token
   * secret. Later attempts get the same token back.
   */
  async createWaitpoint(key, signalName) {
    const reply = await this.#begin({ key, kind: "token", signal_name: signalName });
    const token = reply.result?.token;
    return { token, url: `${this.client.url}/v1/waitpoints/${encodeURIComponent(token)}` };
  }

  /**
   * Continue as a new run: start a run of the same definition with `input` (fresh
   * deadline, journal and limits; same scope, owner and priority) and end this
   * handler, completing the step with { continued_as: workflowId }. Use it for long
   * agents and sessions that would reach the journal's limits. Never returns.
   */
  async continueAsNew(input, { key = "loom:continue" } = {}) {
    const reply = await this.#begin({ key, kind: "continue", input: input ?? null });
    if (reply.state === "completed") throw new ContinueAsNew(reply.result.workflow_id);
    throw new StepError(key, reply.result ?? null);
  }

  /**
   * Wait for the next event of `type` published in this run's scope whose payload
   * matches every condition in `match` (at most 8), each a `path` and one operator:
   * `equals`, `notEquals`, `in`, `notIn` (lists), `gt`, `gte`, `lt`, `lte` (numbers
   * or strings), `exists` (boolean), `contains` or `startsWith`, such as
   * `{ path: ["amount"], gte: 100 }`. Resolves { received: true, event: { id, type, payload } }
   * or { received: false, event: null } after `timeoutMs`. Only events published
   * after the wait was recorded count.
   */
  async waitForEvent(key, type, { match = [], timeoutMs }) {
    const filter = match.map(condition);
    const reply = await this.#pause({ key, kind: "event", event_type: type, filter, timeout_ms: timeoutMs });
    if (reply.wait_outcome === "timed_out") return { received: false, event: null };
    return { received: true, event: reply.result ?? null };
  }

  /**
   * Wait for the first of several things, recorded under `key`. `branches` maps a
   * name to what it waits for: `{ signal: name, schema? }`, `{ message: true }`
   * (the run's next message), `{ event: type, match? }` or `{ child: spawnKey }` (a
   * child this step spawned under that key finishing: { status, workflow_id, output });
   * up to 8, each signal or
   * event type once, and "timeout" is reserved. Resolves `{ name, value }` for the
   * first that came (a message as receive returns it, an event as waitForEvent
   * does), or `{ name: "timeout", value: null }` after `timeoutMs`. The step pauses
   * without holding this worker; later attempts get the recorded answer.
   */
  async waitAny(key, branches, { timeoutMs }) {
    const wire = Object.entries(branches).map(([name, b]) => {
      if (b.message) return { name, message: true };
      if (b.event !== undefined) return { name, event: b.event, filter: (b.match ?? []).map(condition) };
      if (b.child !== undefined) return { name, child: b.child };
      return b.schema === undefined ? { name, signal: b.signal } : { name, signal: b.signal, schema: b.schema };
    });
    const reply = await this.#pause({ key, kind: "wait_any", branches: wire, timeout_ms: timeoutMs });
    if (reply.wait_outcome === "timed_out") return { name: "timeout", value: null };
    return { name: reply.result.name, value: reply.result.value ?? null };
  }

  /**
   * Answer the request that resumed the wait recorded under `key`. The caller's
   * Client.sendRequest receives `value`. A later attempt may repeat the same response.
   */
  async respond(key, value) {
    await this.#begin({ key, kind: "respond", input: value ?? null });
  }

  /**
   * Start a child run of the definition declared as `name`; resolves with its workflow ID.
   * With { detached: true } it is a top-level run that outlives this one (not joinable).
   */
  async spawn(key, name, input = null, { detached = false } = {}) {
    const reply = await this.#begin({ key, kind: "spawn", child: name, input, ...(detached ? { detached: true } : {}) });
    if (reply.state === "completed") return reply.result.workflow_id;
    throw new StepError(key, reply.result ?? null);
  }

  /**
   * Run `fn(item, { index, idempotencyKey })` for every item as its own journaled
   * call `key/0`, `key/1`, ..., at most `concurrency` (1-64) at once, and resolve
   * with the results in order. Each item is the call's recorded input, so a changed
   * list is a journal divergence; completed items are not run again on a later
   * attempt. Other options are `step` options (retry, outputSchema, cache, ...). At
   * most 256 items.
   *
   * Failures: by default the first failure (by index) rejects once the running calls
   * have finished. With `settle: true` every item's outcome is returned instead,
   * `{ ok: true, value }` or `{ ok: false, error: result }` for a recorded failure
   * (StepError); an error the journal did not record still rejects. With
   * `failFast: true` no new call starts after a failure; running calls finish and
   * are recorded, and items never started are `{ ok: false, skipped: true }` (which
   * ones depends on timing). A call that ends the attempt (a Yield) ends it first.
   */
  async map(key, items, fn, { effect = "read_only", concurrency = 8, settle = false, failFast = false, ...options } = {}) {
    const list = [...items];
    if (list.length > 256) throw new RangeError("map takes at most 256 items");
    return this.#concurrently(list.map((item, index) => () =>
      this.step(`${key}/${index}`, effect, (info) => fn(item, { index, ...info }), { ...options, input: item })),
    concurrency, settle, failFast);
  }

  /** Run different journaled calls at once, { key: fn }; resolves with { key: result }. Failures, settle and failFast as for map. */
  async parallel(calls, { effect = "read_only", concurrency = 8, settle = false, failFast = false, ...options } = {}) {
    const keys = Object.keys(calls);
    const results = await this.#concurrently(keys.map((k) => () => this.step(k, effect, calls[k], options)),
      concurrency, settle, failFast);
    return Object.fromEntries(keys.map((k, i) => [k, results[i]]));
  }

  /**
   * Start one child run of the declared definition `name` per input (spawn keys
   * `key/0`, ...) and wait for them all; resolves with each child's { status,
   * workflow_id, output } in input order. At most 64 children.
   */
  async fanOut(key, name, inputs) {
    const list = [...inputs];
    if (list.length < 1 || list.length > 64) throw new RangeError("fanOut takes 1 to 64 inputs");
    const keys = list.map((_, i) => `${key}/${i}`);
    for (let i = 0; i < list.length; i += 1) await this.spawn(keys[i], name, list[i]);
    const joined = await this.join(`${key}/join`, keys);
    return keys.map((k) => joined[k]);
  }

  async #concurrently(thunks, concurrency, settle = false, failFast = false) {
    if (!Number.isInteger(concurrency) || concurrency < 1 || concurrency > 64) throw new RangeError("concurrency is 1 to 64");
    const outcomes = thunks.map(() => ({ skipped: true }));
    let next = 0;
    let failed = false;
    const lane = async () => {
      while (next < thunks.length && !(failFast && failed)) {
        const index = next++;
        try {
          outcomes[index] = { ok: true, value: await thunks[index]() };
        } catch (error) {
          outcomes[index] = { ok: false, error };
          failed = true;
        }
      }
    };
    await Promise.all(Array.from({ length: Math.min(concurrency, thunks.length) }, lane));
    const errors = outcomes.filter((o) => o.ok === false).map((o) => o.error);
    // A Yield ends the attempt before any call's failure.
    const control = errors.find((e) => isYield(e));
    if (control) throw control;
    if (!settle) {
      if (errors.length) throw errors[0];
      return outcomes.map((o) => o.value);
    }
    // A failure the journal did not record fails the attempt, even when settling.
    const unrecorded = errors.find((e) => !(e instanceof StepError));
    if (unrecorded) throw unrecorded;
    return outcomes.map((o) => (o.skipped ? { ok: false, skipped: true }
      : o.ok ? { ok: true, value: o.value } : { ok: false, error: o.error.result }));
  }

  /** Wait for spawned children; resolves with { [spawnKey]: { status, workflow_id, output } }. */
  async join(key, spawnKeys) {
    return (await this.#pause({ key, kind: "join", keys: [...spawnKeys] })).result;
  }

  async #pause(fields) {
    const reply = await this.#begin(fields);
    if (reply.state === "yield") {
      this.yielded = fields.key;
      throw new Yield(fields.key);
    }
    return reply;
  }
}
