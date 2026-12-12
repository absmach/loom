// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Authenticated JSON client for one Loom service URL. No dependencies; uses fetch.

import { LoomError, TransportError } from "./errors.js";
import { streamRun } from "./stream.js";
import { plainCodec } from "./codec.js";

export { LoomError, TransportError };

/**
 * options:
 *   url        Loom service base URL.
 *   token      Bearer token, or a (possibly async) function returning the current one.
 *   headers    Extra request headers.
 *   timeoutMs  Per-request timeout (default 10000).
 *   retries    Retries of a request whose reply was lost (default 3).
 *   fetch      fetch implementation (defaults to globalThis.fetch).
 *
 * Every write it sends is keyed (command_id, request_id or a worker claim), so a
 * request whose reply was lost is retried with the same body.
 */
export class Client {
  constructor({ url, token, headers = {}, timeoutMs = 10000, retries = 3, fetch: fetchImpl, codec } = {}) {
    if (!url) throw new TypeError("url is required");
    this.url = url.replace(/\/$/, "");
    this.token = token;
    this.headers = headers;
    this.timeoutMs = timeoutMs;
    this.retries = retries;
    this.fetch = fetchImpl || globalThis.fetch;
    // Payload encryption (aesGcmCodec): encrypts run inputs, messages and signal
    // values sent, and decrypts runs and stream entries read.
    this.codec = codec ?? plainCodec;
  }

  /** `signal` aborts the request (not retried), for example a waiting discovery at shutdown. */
  async request(method, path, body, { timeoutMs = this.timeoutMs, signal } = {}) {
    const data = body === undefined ? undefined : JSON.stringify(body);
    let last;
    for (let attempt = 0; attempt <= this.retries; attempt++) {
      const auth = typeof this.token === "function" ? await this.token() : this.token;
      let response;
      try {
        response = await this.fetch(this.url + path, {
          method,
          headers: {
            accept: "application/json",
            ...(data === undefined ? {} : { "content-type": "application/json" }),
            ...(auth ? { authorization: `Bearer ${auth}` } : {}),
            ...this.headers,
          },
          body: data,
          signal: signal ? AbortSignal.any([AbortSignal.timeout(timeoutMs), signal]) : AbortSignal.timeout(timeoutMs),
        });
      } catch (error) {
        if (signal?.aborted) throw error;
        last = error;
        if (attempt < this.retries) await sleep(Math.min(200 * 2 ** attempt, 2000));
        continue;
      }
      const text = await response.text();
      let payload = null;
      try {
        payload = text ? JSON.parse(text) : null;
      } catch {
        payload = null;
      }
      if (!response.ok) throw new LoomError(response.status, payload?.error?.code ?? null, payload);
      return payload;
    }
    throw new TransportError(`no reply from Loom: ${last?.message ?? last}`, last);
  }

  post(path, body, options) {
    return this.request("POST", path, body, options);
  }

  get(path, options) {
    return this.request("GET", path, undefined, options);
  }

  /** Start a run. `body` is the submit body: command_id, workflow, version, host_run_id, input, priority?. */
  async submit(body) {
    return this.post("/v1/runs", await this.#encodeInput(body));
  }

  /** Submit 1..100 runs in one call; each item is accepted or rejected independently, in order. */
  async submitMany(runs) {
    return this.post("/v1/runs/bulk", { runs: await Promise.all(runs.map((r) => this.#encodeInput(r))) });
  }

  async getRun(runId) {
    return this.codec.decode(await this.get(`/v1/runs/${encodeURIComponent(runId)}`));
  }

  async #encodeInput(body) {
    return "input" in (body ?? {}) ? { ...body, input: await this.codec.encode(body.input) } : body;
  }

  async #encodeValue(body) {
    return "value" in (body ?? {}) ? { ...body, value: await this.codec.encode(body.value) } : body;
  }

  /** List runs; `query` holds list filters such as status, limit and cursor. */
  listRuns(query = {}) {
    const params = new URLSearchParams();
    for (const [key, value] of Object.entries(query)) {
      if (value === undefined || value === null) continue;
      // Search conditions travel as one JSON parameter.
      if (key === "where") {
        params.append(key, JSON.stringify(value));
        continue;
      }
      for (const v of Array.isArray(value) ? value : [value]) params.append(key, String(v));
    }
    const qs = params.toString();
    return this.get(`/v1/runs${qs ? `?${qs}` : ""}`);
  }

  /** Set or delete a run's metadata keys: [{ op: "set", key, value } | { op: "delete", key }]. */
  updateMetadata(runId, updates) {
    return this.post(`/v1/runs/${encodeURIComponent(runId)}/metadata`, { updates });
  }

  /** Run a recorded run's definition again as a new run: { command_id, input? }. */
  replay(runId, body) {
    return this.post(`/v1/runs/${encodeURIComponent(runId)}/replay`, body);
  }

  /**
   * Send a message to a run's inbox: { message_id, value }. It queues until a step
   * receives it (ctx.receive), in order and once; a resend of the same message_id is
   * harmless. Resolves { sequence }.
   */
  async sendMessage(runId, body) {
    return this.post(`/v1/runs/${encodeURIComponent(runId)}/messages`, await this.#encodeValue(body));
  }

  /**
   * Message the active run started under `key`, or start it and queue the message
   * (signal-with-start on the inbox): the submit body without command_id, plus
   * { key, message_id, value }. Resolves { workflow_id, generation, started, sequence }.
   */
  async messageWithStart(body) {
    return this.post("/v1/runs/message-with-start", await this.#encodeValue(await this.#encodeInput(body)));
  }

  /**
   * Ask the code of the run's running step: the handler it registered with
   * ctx.onQuery(name) answers with `args`. Resolves the answer; rejects with
   * query_unavailable (nothing running on a worker), unknown_query, query_failed
   * or query_timeout (default 5000 ms, at most 30000). Nothing is recorded.
   */
  async query(runId, name, args = null, { timeoutMs } = {}) {
    const reply = await this.post(`/v1/runs/${encodeURIComponent(runId)}/queries`, {
      name, args: await this.codec.encode(args), ...(timeoutMs ? { timeout_ms: timeoutMs } : {}),
    });
    return this.codec.decode(reply.result ?? null);
  }

  /**
   * A run read token for a browser (server-side only, with an application
   * credential): it reads this run and its stream, nothing else, until it expires.
   * Resolves { token, workflow_id, expires_at_unix_ms }. Needs the server's
   * `read_tokens` secret.
   */
  createReadToken(runId, { ttlSeconds } = {}) {
    return this.post(`/v1/runs/${encodeURIComponent(runId)}/read-tokens`, ttlSeconds ? { ttl_seconds: ttlSeconds } : {});
  }

  /**
   * Read one key of the caller's scope's durable memory: { store, key, value,
   * revision, updated_at_unix_ms, updated_by } (revision 0: absent).
   */
  async getMemory(store, key) {
    const reply = await this.get(`/v1/memory/${encodeURIComponent(store)}/${encodeURIComponent(key)}`);
    return { ...reply, value: await this.codec.decode(reply.value) };
  }

  /**
   * Write one key of the caller's scope's durable memory. With `expectedRevision`
   * (0: the key must not exist) a mismatch rejects with stale_revision.
   * Resolves { written, revision }.
   */
  async putMemory(store, key, value, { expectedRevision, ttlMs } = {}) {
    const body = { value: await this.codec.encode(value ?? null) };
    if (expectedRevision !== undefined && expectedRevision !== null) body.expected_revision = expectedRevision;
    if (ttlMs !== undefined && ttlMs !== null) body.ttl_ms = ttlMs;
    return this.post(`/v1/memory/${encodeURIComponent(store)}/${encodeURIComponent(key)}`, body);
  }

  /**
   * List keys of one store of the caller's scope's durable memory, in key order:
   * { prefix, after, limit } (at most 100). Resolves { entries, next }.
   */
  async listMemory(store, { prefix, after, limit } = {}) {
    const params = new URLSearchParams();
    for (const [k, v] of Object.entries({ prefix, after, limit })) if (v !== undefined && v !== null) params.append(k, String(v));
    const qs = params.toString();
    const reply = await this.get(`/v1/memory/${encodeURIComponent(store)}${qs ? `?${qs}` : ""}`);
    return { ...reply, entries: await Promise.all(reply.entries.map(async (e) => ({ ...e, value: await this.codec.decode(e.value) }))) };
  }

  /** Delete one key of the caller's scope's durable memory. Resolves { deleted }. */
  deleteMemory(store, key, { expectedRevision } = {}) {
    const body = expectedRevision !== undefined && expectedRevision !== null ? { expected_revision: expectedRevision } : {};
    return this.post(`/v1/memory/${encodeURIComponent(store)}/${encodeURIComponent(key)}/delete`, body);
  }

  /**
   * Deploy workflow definitions to the running server, with an operator token.
   * `operations` sets how new operations run, by "name@version". Repeating a deployment
   * changes nothing. A refusal is a LoomError with code "deployment_refused" whose
   * body.error.problems lists every problem.
   */
  deploy(workflows, { operations = {}, dryRun = false } = {}) {
    return this.post("/v1/deployments", { workflows, operations, dry_run: dryRun });
  }

  /** Stop new runs of versions deployed with `deploy`, given as [name, version] pairs. */
  retire(workflows, { operations = [], dryRun = false } = {}) {
    return this.post("/v1/deployments/retire", { workflows, operations, dry_run: dryRun });
  }

  /** The deployed workflows, the last retired, the operations, and what became of the server's folder. */
  deployments() {
    return this.get("/v1/deployments");
  }

  /** One deployed version with its definition, also when it was retired. */
  deployment(name, version) {
    return this.get(`/v1/deployments/${encodeURIComponent(name)}/${encodeURIComponent(version)}`);
  }

  /**
   * The instance's shared rate limiters and their busiest buckets: { limiters:
   * [{ name, limit, period_ms, partition, max_keys, active_keys, buckets: [{ key,
   * available, full_in_ms }] }] }.
   */
  rateLimits() {
    return this.get("/v1/rate-limits");
  }

  /**
   * The instance's circuit breakers: { circuit_breakers: [{ name, state ("closed",
   * "open" or "half_open"), automatic_state, override, recent_failures,
   * probes_in_flight, opened_count, config, opened_at_unix_ms?, retry_at_unix_ms? }] }.
   */
  circuitBreakers() {
    return this.get("/v1/circuit-breakers");
  }

  /**
   * Run a finished run again from one step: { command_id, step_id, host_run_id?, journal?,
   * step_inputs? }. That step and every step after it run again; the others keep their
   * results, and with journal "reuse" (the default) unchanged recorded calls are reused.
   * step_inputs ([{ step_id, input }]) corrects steps' inputs; each also runs again.
   * allow_active: true also forks a run that is still active (see fork).
   */
  rewind(runId, body) {
    return this.post(`/v1/runs/${encodeURIComponent(runId)}/rewind`, body);
  }

  /**
   * Fork a run, active or finished, from one step into a new run that reuses the
   * steps before it and runs from there (for example with other step_inputs); the
   * original goes on unchanged. A step still running outside the forked part
   * refuses it (step_still_running). Takes rewind's body.
   */
  fork(runId, body) {
    return this.post(`/v1/runs/${encodeURIComponent(runId)}/fork`, body);
  }

  /** Development server only (`mix loom.serve`): the virtual clock. */
  devTime() {
    return this.get("/v1/dev/time");
  }

  /** Development server only: move the virtual clock forward by `ms`, firing what becomes due. */
  advanceTime(ms) {
    return this.post("/v1/dev/time/advance", { ms });
  }

  /**
   * Development server only: jump the virtual clock to the next timer (`skipped`
   * says whether there was one). With `workflowId`, only while that run waits on
   * time alone, so a wait for a signal, answer or approval is never timed out.
   */
  skipTime({ workflowId } = {}) {
    return this.post("/v1/dev/time/skip", workflowId ? { workflow_id: workflowId } : {});
  }

  /**
   * Development server only: inject a fault, such as { kind: "crash", key: "charge",
   * at: "after_call" } (see Loom.Testing.inject_fault). Kinds: crash (at before_call,
   * after_call or after_commit of a journaled call), outcome (uncertain or failed),
   * lose_lease and partition (duration_ms); attempt, times, step and workflow_id narrow it.
   */
  injectFault(fault) {
    return this.post("/v1/dev/faults", fault);
  }

  /** Development server only: the injected faults, each with how often it fired. */
  faults() {
    return this.get("/v1/dev/faults");
  }

  /** Development server only: remove every injected fault. */
  clearFaults() {
    return this.post("/v1/dev/faults/clear", {});
  }

  /**
   * Deliver a signal: { command_id, step_id, signal_name, value, expected_revision?,
   * wait_ms?, wait_key? }. One that comes before its step waits is held until the
   * step does, for up to `wait_ms` (default 10000, at most 60000; 0 answers at once).
   * Refusals: `signal_not_waiting` (not waiting yet: try again later),
   * `wait_closed` (the wait is over), `workflow_not_active` (the run is not active;
   * `error.body.error.run_status` says whether it ended). Each refusal carries
   * `run_status`, `revision` and `step_status`. `wait_key` names the journaled wait
   * it is for, when code waits for the same signal more than once.
   */
  async signal(runId, body) {
    const held = { wait_ms: 10_000, ...body };
    return this.#revised(runId, "signals", await this.#encodeValue(held), { timeoutMs: this.timeoutMs + held.wait_ms });
  }

  /** Cancel a run: { command_id, reason, expected_revision? } (the current revision when omitted). */
  cancel(runId, body) {
    return this.#revised(runId, "cancel", body);
  }

  /** Resume a suspended run: { command_id, expected_revision? }. */
  resume(runId, body) {
    return this.#revised(runId, "resume", body);
  }

  // A command naming a revision. Given one, a stale revision is the caller's to
  // handle; otherwise the current one is read, and read again if the run moved on
  // before the command arrived (a step's own progress).
  async #revised(runId, action, body, options) {
    const path = `/v1/runs/${encodeURIComponent(runId)}/${action}`;
    if (body.expected_revision !== undefined) return this.post(path, body, options);
    for (let attempt = 0; ; attempt++) {
      try {
        return await this.post(path, { ...body, expected_revision: (await this.getRun(runId)).revision }, options);
      } catch (error) {
        if (!(error instanceof LoomError) || error.code !== "stale_revision" || attempt === 4) throw error;
        await sleep(50 * (attempt + 1));
      }
    }
  }

  /**
   * Read the run until its status is one of `statuses` (default: finished) and
   * resolve it; rejects after `timeoutMs` (default 60000).
   */
  async waitFor(runId, { statuses = ["completed", "failed", "cancelled", "rejected"], timeoutMs = 60000, intervalMs = 250 } = {}) {
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      const run = await this.getRun(runId);
      if (statuses.includes(run.status)) return run;
      if (Date.now() >= deadline) throw new Error(`run ${runId} is still ${run.status}`);
      await sleep(intervalMs);
    }
  }

  /** One page of the run's events: { events, next_cursor, has_more }. */
  events(runId, { afterSequence = 0, limit = 100, types } = {}) {
    const params = new URLSearchParams({ after_sequence: String(afterSequence), limit: String(limit) });
    if (types) params.set("types", JSON.stringify(types));
    return this.get(`/v1/runs/${encodeURIComponent(runId)}/events?${params}`);
  }

  /** A journaled step's recorded calls, sleeps, waits and markers. */
  async journal(runId, stepId) {
    return this.codec.decode(await this.get(`/v1/runs/${encodeURIComponent(runId)}/steps/${encodeURIComponent(stepId)}/journal`));
  }

  /** Deliver `value` to the step that created the waitpoint `token`. */
  async completeWaitpoint(token, value = null, { waitMs = 10_000 } = {}) {
    return this.post(`/v1/waitpoints/${encodeURIComponent(token)}`,
      { value: await this.codec.encode(value), wait_ms: waitMs }, { timeoutMs: this.timeoutMs + waitMs });
  }

  /** Publish an event: { event_id, type, payload }; starts matching triggers and wakes matching waits. */
  /**
   * Create a schedule that starts runs of a workflow the server serves: exactly one
   * of `cron` (in `timezone`), `interval_ms` or `once` (at `start_at_unix_ms`, UTC).
   * Defaults: start now, timezone UTC, misfire "skip" with a 60 s grace, paused
   * (as every new schedule: enable it with `enabled: true` or setSchedule later);
   * `overlap` is allow, forbid, buffer_one or cancel_other. The same command_id
   * returns the same receipt.
   */
  async createSchedule({ command_id, schedule_id, workflow, version, input = null, cron, interval_ms, once,
    timezone = "UTC", start_at_unix_ms, misfire = "skip", misfire_grace_ms = 60_000, overlap, enabled = false,
    reason = "created by the JavaScript client" }) {
    if ([cron, interval_ms, once || undefined].filter((v) => v !== undefined && v !== null).length !== 1) {
      throw new TypeError("give exactly one of cron, interval_ms and once");
    }
    const body = { command_id, schedule_id, workflow, version, input: await this.codec.encode(input), reason, timezone,
      misfire, misfire_grace_ms, enabled, start_at_unix_ms: start_at_unix_ms ?? Date.now() };
    if (cron !== undefined) body.cron = cron;
    if (interval_ms !== undefined) body.interval_ms = interval_ms;
    if (once) body.once = true;
    if (overlap !== undefined) body.overlap = overlap;
    return this.post("/v1/schedules", body);
  }

  /** One page of schedules: { schedules, ... }. */
  schedules({ afterId, limit = 100 } = {}) {
    const params = new URLSearchParams({ limit: String(limit) });
    if (afterId) params.set("after_id", afterId);
    return this.get(`/v1/schedules?${params}`);
  }

  /** A schedule: its rule, enabled, revision, next due time and pending occurrence. */
  schedule(id) { return this.get(`/v1/schedules/${encodeURIComponent(id)}`); }

  /** Enable or pause a schedule: { command_id, enabled, reason, expected_revision? }. */
  setSchedule(id, body) { return this.#revisedObject(`/v1/schedules/${encodeURIComponent(id)}`, "set", body); }

  /** Start one run of the schedule now: { command_id, reason, expected_revision? }. */
  triggerSchedule(id, body) { return this.#revisedObject(`/v1/schedules/${encodeURIComponent(id)}`, "trigger", body); }

  /** Run every slot in [start_at_unix_ms, end_before_unix_ms): { command_id, start_at_unix_ms, end_before_unix_ms, reason }. */
  backfillSchedule(id, body) { return this.#revisedObject(`/v1/schedules/${encodeURIComponent(id)}`, "backfill", body); }

  /** The schedule's occurrences: which slots ran, were skipped or are pending. */
  scheduleHistory(id, { afterSequence = 0, limit = 100 } = {}) {
    const params = new URLSearchParams({ after_sequence: String(afterSequence), limit: String(limit) });
    return this.get(`/v1/schedules/${encodeURIComponent(id)}/history?${params}`);
  }

  /** The receipt of an earlier schedule command. */
  scheduleResult(commandId) { return this.get(`/v1/schedule-commands/${encodeURIComponent(commandId)}`); }

  /** Runs started by schedules (discovery query: limit, cursor, ...). */
  scheduledRuns(query = {}) {
    const params = new URLSearchParams(Object.entries(query).filter(([, v]) => v !== undefined && v !== null).map(([k, v]) => [k, String(v)]));
    return this.get(`/v1/scheduled-runs${params.size ? `?${params}` : ""}`);
  }

  /**
   * Start a run for every published event of `event_type` whose payload matches
   * every condition in `filter` (as for waitForEvent, in wire form); `batch`
   * ({ max_size, timeout_ms, key }) starts one run per batch instead.
   */
  async createEventTrigger({ command_id, trigger_id, event_type, workflow, version, input = null, filter, batch,
    enabled = true, reason = "created by the JavaScript client" }) {
    const body = { command_id, trigger_id, event_type, workflow, version, input: await this.codec.encode(input), enabled, reason };
    if (filter?.length) body.filter = filter;
    if (batch) body.batch = batch;
    return this.post("/v1/event-triggers", body);
  }

  /** The event triggers this credential may read: { event_triggers }. */
  eventTriggers() { return this.get("/v1/event-triggers"); }

  eventTrigger(id) { return this.get(`/v1/event-triggers/${encodeURIComponent(id)}`); }

  /** Enable or disable an event trigger: { command_id, enabled, reason, expected_revision? }. */
  setEventTrigger(id, body) { return this.#revisedObject(`/v1/event-triggers/${encodeURIComponent(id)}`, "set", body); }

  // A command on a schedule or trigger naming its revision: the given one, or the
  // current one, read again if another command moved it meanwhile.
  async #revisedObject(path, action, body) {
    if (body.expected_revision !== undefined) return this.post(`${path}/${action}`, body);
    for (let attempt = 0; ; attempt += 1) {
      try {
        return await this.post(`${path}/${action}`, { ...body, expected_revision: (await this.get(path)).revision });
      } catch (error) {
        if (!(error instanceof LoomError) || error.code !== "stale_revision" || attempt === 4) throw error;
        await new Promise((r) => setTimeout(r, 50 * (attempt + 1)));
      }
    }
  }

  publishEvent(body) {
    return this.post("/v1/events", body);
  }

  /**
   * Pause a run: { command_id, reason } (optionally expected_revision). No new
   * attempt starts and a running journaled step stops at its next call.
   */
  pause(runId, body) {
    return this.post(`/v1/runs/${encodeURIComponent(runId)}/pause`, body);
  }

  /**
   * Answer a question a journaled step asked with ctx.ask: { command_id, step_id,
   * key?, answer, expected_revision? }. The answer must satisfy the question's
   * answer schema; it is sent as is (not through the payload codec).
   */
  answer(runId, body) {
    return this.post(`/v1/runs/${encodeURIComponent(runId)}/answers`, body);
  }

  /**
   * Score a run's result, in any status: { score_id, name, value, comment? }. The
   * score_id deduplicates. Resolves the recorded score.
   */
  scoreRun(runId, body) {
    return this.post(`/v1/runs/${encodeURIComponent(runId)}/scores`, body);
  }

  /** Average scores per workflow, worker build and name: { workflow?, worker_build?, name? }. */
  scoreSummary(query = {}) {
    const params = new URLSearchParams();
    for (const [k, v] of Object.entries(query)) if (v !== undefined && v !== null) params.append(k, String(v));
    const qs = params.toString();
    return this.get(`/v1/scores${qs ? `?${qs}` : ""}`);
  }

  /**
   * Replace a run's breakpoints, where it pauses by itself: { command_id,
   * breakpoints: [{ step_id, key_prefix? }] } ([] clears them). Submissions take
   * `breakpoints` too.
   */
  async setBreakpoints(runId, body) {
    return this.post(`/v1/runs/${encodeURIComponent(runId)}/breakpoints`, body);
  }

  /**
   * Move the timer of a step that sleeps or waits: { command_id, step_id,
   * wake_at_unix_ms or delay_ms (0: now), reason }. Clamped to between now
   * and the run's deadline; resolves { deadline_unix_ms }.
   */
  async rescheduleTimer(runId, body) {
    return this.post(`/v1/runs/${encodeURIComponent(runId)}/reschedule`, body);
  }

  /**
   * Complete or skip a stuck step: { command_id, step_id, outcome: "completed" | "skipped",
   * output?, reason }. The step must be waiting with no attempt running. In a suspended
   * run, state what happened to a step whose attempt is uncertain: "completed" (with
   * output) or "failed". After the run ended, the same settles the step's uncertain
   * attempt alone, releasing its outstanding-operation slot.
   */
  async resolveStep(runId, body) {
    const encoded = "output" in body ? { ...body, output: await this.codec.encode(body.output) } : body;
    return this.post(`/v1/runs/${encodeURIComponent(runId)}/resolve-step`, encoded);
  }

  /** Unpause a paused run: { command_id, reason }; its steps resume. */
  unpause(runId, body) {
    return this.post(`/v1/runs/${encodeURIComponent(runId)}/unpause`, body);
  }

  /**
   * Act on the runs a search selects, in a bounded batch: { command_id, reason,
   * operation, selection, limit?, step_id?, journal?, value? }. operation is
   * cancel, pause, unpause, resume, retry, rewind or message; selection takes
   * the list filters (status, name, tag, search, where, time range), at least one.
   * Resolves with the batch view; call again with the same body while it is pending.
   */
  bulkSelect(body) {
    return this.post("/v1/bulk/select", body);
  }

  /** What bulkSelect would act on, without acting: { operation, selection, limit? }. */
  bulkPreview(body) {
    return this.post("/v1/bulk/preview", body);
  }

  /** A bulk command's per-run results. */
  bulkResult(commandId) {
    return this.get(`/v1/bulk-commands/${encodeURIComponent(commandId)}`);
  }

  /**
   * Send a synchronous request to a step waiting in code; resolves with its response.
   * Retrying the same requestId returns the same response. A step that is not
   * waiting for `name` yet gets it queued until its next wait for `name`. Rejects
   * with LoomError code `request_not_accepted` if the step finished before it was
   * delivered, `request_queue_full` past 32 queued, and `request_timeout` (504) if
   * it did not answer in time.
   */
  async sendRequest(runId, { requestId, stepId, name, value, timeoutMs = 30000 }) {
    const reply = await this.post(
      `/v1/runs/${encodeURIComponent(runId)}/requests`,
      { request_id: requestId, step_id: stepId, name, value: await this.codec.encode(value ?? null), timeout_ms: timeoutMs },
      { timeoutMs: Math.max(this.timeoutMs, timeoutMs + 5000) },
    );
    return this.codec.decode(reply.response ?? null);
  }

  /** Async iterator over a run's stream entries until the run finishes (see streamRun). */
  follow(runId, options = {}) {
    const entries = streamRun({ url: this.url, token: this.token, headers: this.headers, fetch: this.fetch, runId, ...options });
    if (this.codec === plainCodec) return entries;
    const codec = this.codec;
    return (async function* decrypted() {
      for await (const entry of entries) yield { ...entry, data: await codec.decode(entry.data) };
    })();
  }
}

export function sleep(ms, signal) {
  return new Promise((resolve) => {
    if (signal?.aborted) return resolve();
    const timer = setTimeout(resolve, ms);
    signal?.addEventListener("abort", () => { clearTimeout(timer); resolve(); }, { once: true });
  });
}
