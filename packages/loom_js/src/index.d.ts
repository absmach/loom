// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Type declarations for loom-sdk. Wire bodies keep Loom's snake_case field names.

export type Json = null | boolean | number | string | Json[] | { [key: string]: Json };
export type Token = string | (() => string | Promise<string>);
export type Effect = "read_only" | "billable" | "idempotent_mutation" | "uncertain_mutation";
export type Priority = "low" | "normal" | "high" | "critical";

export class LoomError extends Error {
  constructor(status: number, code: string | null, body?: unknown);
  status: number;
  code: string | null;
  body: unknown;
}
export class TransportError extends Error {}

export interface ClientOptions {
  url: string;
  token?: Token;
  headers?: Record<string, string>;
  timeoutMs?: number;
  retries?: number;
  fetch?: typeof fetch;
  /** Encrypts run inputs, messages and signal values sent; decrypts runs and stream entries read. */
  codec?: Codec;
}

export interface Submission {
  command_id: string;
  workflow: string;
  version: string;
  host_run_id: string;
  input: Json;
  priority?: Priority;
  session?: Json;
  expected_definition_digest?: string;
  tags?: string[];
  /** Cancel the run as expired if it is still held this long after submission. */
  ttl_ms?: number;
  /** The command_id deduplicates only this long after its run was created (1 s to 365 days). */
  idempotency_window_ms?: number;
  /** Start later: at this instant, or after delay_ms (at most a year); not both. */
  start_at_unix_ms?: number;
  delay_ms?: number;
}

export type BulkItem =
  | { command_id: string; status: "accepted"; workflow_id: string }
  | { command_id: string; status: "rejected"; error: { code: string; [key: string]: unknown } };

export interface StreamEntry {
  sequence: number;
  channel: string;
  data: Json;
  step_id: string;
  attempt_id: string;
  at_unix_ms: number;
}

export interface FollowOptions {
  after?: number;
  waitMs?: number;
  limit?: number;
  signal?: AbortSignal;
}

/** A path and exactly one operator: equals, not_equals, in, not_in, gt, gte, lt, lte, exists, contains or starts_with. */
export type BulkOperation = "cancel" | "pause" | "unpause" | "resume" | "retry" | "rewind" | "message";
/** The run list filters a bulk command selects by; at least one. */
export interface RunSelection {
  status?: string;
  name?: string;
  tag?: string;
  search?: string;
  where?: SearchCondition[];
  worker_build?: string;
  created_from_unix_ms?: number;
  created_before_unix_ms?: number;
  scan_limit?: number;
}
/** One key of a durable memory store in a listing. */
export interface MemoryEntry<T = Json> {
  key: string;
  value: T;
  revision: number;
  updated_at_unix_ms: number;
  expires_at_unix_ms: number | null;
  /** The value is too large for a listing recorded in a step (`value` is null): read it with `getMemory`. */
  value_omitted?: true;
}

export type SearchCondition = ({ path: string[] } & { [operator: string]: Json })
  | { any_of: SearchCondition[] } | { all_of: SearchCondition[] };

export class Client {
  constructor(options: ClientOptions);
  url: string;
  request<T = any>(method: string, path: string, body?: unknown, options?: { timeoutMs?: number }): Promise<T>;
  post<T = any>(path: string, body: unknown, options?: { timeoutMs?: number }): Promise<T>;
  get<T = any>(path: string, options?: { timeoutMs?: number }): Promise<T>;
  submit(body: Submission): Promise<{ workflow_id: string; [key: string]: unknown }>;
  submitMany(runs: Submission[]): Promise<{ schema_version: number; runs: BulkItem[] }>;
  getRun(runId: string): Promise<any>;
  /** `where`: up to 8 conditions on paths rooted at "metadata" or "input", e.g. { path: ["metadata", "stage"], equals: "review" }. */
  listRuns(query?: { where?: SearchCondition[] } & Record<string, string | number | boolean | Array<string | number> | SearchCondition[] | undefined>): Promise<any>;
  /** Held until the step waits, up to `wait_ms` (default 10000, at most 60000). Refusals carry `run_status`, `revision` and `step_status`. */
  signal(runId: string, body: { command_id: string; expected_revision?: number; step_id: string; signal_name: string; value: Json; wait_ms?: number; wait_key?: string }): Promise<any>;
  /** expected_revision defaults to the run's current revision. */
  cancel(runId: string, body: { command_id: string; expected_revision?: number; reason: string }): Promise<any>;
  resume(runId: string, body: { command_id: string; expected_revision?: number }): Promise<any>;
  createSchedule(body: { command_id: string; schedule_id: string; workflow: string; version: string; input?: Json;
    cron?: string; interval_ms?: number; once?: boolean; timezone?: string; start_at_unix_ms?: number;
    misfire?: "skip" | "coalesce"; misfire_grace_ms?: number; overlap?: "allow" | "forbid" | "buffer_one" | "cancel_other";
    enabled?: boolean; reason?: string }): Promise<any>;
  schedules(options?: { afterId?: string; limit?: number }): Promise<any>;
  schedule(id: string): Promise<any>;
  setSchedule(id: string, body: { command_id: string; enabled: boolean; reason: string; expected_revision?: number }): Promise<any>;
  triggerSchedule(id: string, body: { command_id: string; reason: string; expected_revision?: number }): Promise<any>;
  backfillSchedule(id: string, body: { command_id: string; start_at_unix_ms: number; end_before_unix_ms: number; reason: string; expected_revision?: number }): Promise<any>;
  scheduleHistory(id: string, options?: { afterSequence?: number; limit?: number }): Promise<any>;
  scheduleResult(commandId: string): Promise<any>;
  scheduledRuns(query?: { [key: string]: string | number | boolean }): Promise<any>;
  createEventTrigger(body: { command_id: string; trigger_id: string; event_type: string; workflow: string; version: string;
    input?: Json; filter?: Json[]; batch?: { max_size?: number; timeout_ms?: number; key: string[] }; enabled?: boolean; reason?: string }): Promise<any>;
  eventTriggers(): Promise<any>;
  eventTrigger(id: string): Promise<any>;
  setEventTrigger(id: string, body: { command_id: string; enabled: boolean; reason: string; expected_revision?: number }): Promise<any>;
  /** Answer a question a journaled step asked with ctx.ask. */
  answer(runId: string, body: { command_id: string; step_id: string; key?: string; answer: Json; expected_revision?: number }): Promise<any>;
  /** Complete or skip a step that waits with no attempt running. */
  /** Score a run's result, in any status; score_id deduplicates. */
  scoreRun(runId: string, body: { score_id: string; name: string; value: number; comment?: string }): Promise<{ score_id: string; name: string; value: number; comment?: string; source: Json; recorded_at_unix_ms: number }>;
  /** Average scores per workflow, worker build and score name. */
  scoreSummary(query?: { workflow?: string; worker_build?: string; name?: string }): Promise<{ scores: { workflow: string; worker_build: string | null; name: string; count: number; average: number; min: number; max: number; last_at_unix_ms: number }[] }>;
  /** Replace a run's breakpoints: before operation step step_id, or a journaled call whose key starts with key_prefix. */
  setBreakpoints(runId: string, body: { command_id: string; breakpoints: { step_id: string; key_prefix?: string }[]; expected_revision?: number }): Promise<{ accepted: boolean }>;
  /** Move a sleeping or waiting step's timer: exactly one of wake_at_unix_ms and delay_ms (0: now). */
  rescheduleTimer(runId: string, body: { command_id: string; step_id: string; wake_at_unix_ms?: number; delay_ms?: number; reason: string; expected_revision?: number }): Promise<{ accepted: boolean; deadline_unix_ms: number }>;
  resolveStep(runId: string, body: { command_id: string; step_id: string; outcome: "completed" | "skipped" | "failed"; output?: Json; reason: string; expected_revision?: number }): Promise<any>;
  waitFor(runId: string, options?: { statuses?: string[]; timeoutMs?: number; intervalMs?: number }): Promise<any>;
  events(runId: string, options?: { afterSequence?: number; limit?: number; types?: string[] }): Promise<any>;
  journal(runId: string, stepId: string): Promise<any>;
  completeWaitpoint(token: string, value?: Json, options?: { waitMs?: number }): Promise<any>;
  publishEvent(body: { event_id: string; type: string; payload: Json }): Promise<any>;
  pause(runId: string, body: { command_id: string; reason: string; expected_revision?: number }): Promise<any>;
  unpause(runId: string, body: { command_id: string; reason: string; expected_revision?: number }): Promise<any>;
  bulkSelect(body: {
    command_id: string;
    reason: string;
    operation: BulkOperation;
    selection: RunSelection;
    limit?: number;
    step_id?: string;
    journal?: "reuse" | "fresh";
    value?: unknown;
  }): Promise<any>;
  bulkPreview(body: { operation: BulkOperation; selection: RunSelection; limit?: number }): Promise<any>;
  bulkResult(commandId: string): Promise<any>;
  updateMetadata(runId: string, updates: MetadataUpdate[]): Promise<{ workflow_id: string; metadata: Record<string, Json> }>;
  sendMessage(runId: string, body: { message_id: string; value: Json }): Promise<{ workflow_id: string; message_id: string; sequence: number }>;
  /** Ask the running step's code (ctx.onQuery) for live state; nothing is recorded. */
  query(runId: string, name: string, args?: Json, options?: { timeoutMs?: number }): Promise<Json>;
  rateLimits(): Promise<{ limiters: RateLimiter[] }>;
  /** One key of the caller's scope's durable memory (revision 0: absent). */
  getMemory<T = Json>(store: string, key: string): Promise<{ store: string; key: string; value: T | null; revision: number; updated_at_unix_ms: number | null; updated_by: Json }>;
  /** Write one key; expectedRevision (0: must not exist) rejects with stale_revision on a mismatch. */
  putMemory(store: string, key: string, value: Json, options?: { expectedRevision?: number; ttlMs?: number }): Promise<{ written: true; revision: number }>;
  /** List a store's keys by prefix (at most 100 and about 1 MiB of values per page). */
  listMemory<T = Json>(store: string, options?: { prefix?: string; after?: string; limit?: number }): Promise<{ store: string; entries: MemoryEntry<T>[]; next: string | null }>;
  deleteMemory(store: string, key: string, options?: { expectedRevision?: number }): Promise<{ deleted: boolean }>;
  circuitBreakers(): Promise<{ circuit_breakers: CircuitBreaker[] }>;
  /** A run read token for a browser; call it on your backend. */
  createReadToken(runId: string, options?: { ttlSeconds?: number }): Promise<{ token: string; workflow_id: string; expires_at_unix_ms: number }>;
  /** Message the key's active run, or start it with this submission (no command_id). */
  messageWithStart(body: {
    key: string; workflow: string; version: string; host_run_id: string; input: Json;
    message_id: string; value: Json; tags?: string[]; priority?: string; ttl_ms?: number;
  }): Promise<{ workflow_id: string; generation: number; started: boolean; sequence: number }>;
  replay(runId: string, body: { command_id: string; input?: Json; host_run_id?: string }): Promise<{ workflow_id: string }>;
  /** Development server only (`mix loom.serve`): the virtual clock, advanced or skipped to the next timer. */
  devTime(): Promise<{ mode: "virtual" | "real"; now_unix_ms: number; offset_ms: number; next_timer_unix_ms: number | null; timers: number }>;
  advanceTime(ms: number): Promise<{ now_unix_ms: number }>;
  skipTime(options?: { workflowId?: string }): Promise<{ now_unix_ms: number; skipped: boolean }>;
  /** Development server only: inject a fault (crash, outcome, lose_lease or partition). */
  injectFault(fault: Fault): Promise<{ fault_id: number }>;
  faults(): Promise<{ faults: Array<Fault & { fault_id: number; fired: number }> }>;
  clearFaults(): Promise<{ faults: [] }>;
  rewind(runId: string, body: {
    command_id: string;
    step_id: string;
    host_run_id?: string;
    journal?: "reuse" | "fresh";
    /** Corrected inputs; each corrected step also runs again, with what depends on it. */
    step_inputs?: Array<{ step_id: string; input: Json }>;
    /** Also fork a run that is still active. */
    allow_active?: boolean;
  }): Promise<{ workflow_id: string; reused_steps: string[]; rerun_steps: string[] }>;
  /** Fork a run, active or finished, from a step (POST /v1/runs/{id}/fork). */
  fork(runId: string, body: {
    command_id: string;
    step_id: string;
    host_run_id?: string;
    journal?: "reuse" | "fresh";
    step_inputs?: Array<{ step_id: string; input: Json }>;
  }): Promise<{ workflow_id: string; reused_steps: string[]; rerun_steps: string[] }>;
  sendRequest(runId: string, request: { requestId: string; stepId: string; name: string; value: Json; timeoutMs?: number }): Promise<Json>;
  follow(runId: string, options?: FollowOptions): AsyncGenerator<StreamEntry, void>;
}

export interface StreamOptions extends FollowOptions {
  url: string;
  runId: string;
  token?: Token;
  headers?: Record<string, string>;
  fetch?: typeof fetch;
}
export function streamRun(options: StreamOptions): AsyncGenerator<StreamEntry, void>;
export function followRun(
  options: StreamOptions & { onEntry?: (entry: StreamEntry) => unknown },
): Promise<{ after: number; workflowStatus: string | null }>;
export class LoomStreamError extends LoomError {}

export const EFFECTS: readonly Effect[];
export class Yield extends Error {
  key: string;
}
export function isYield(error: unknown): error is Yield;
export class Failed extends Error {
  constructor(output?: Json, options?: { retryable?: boolean; retryAfterMs?: number });
  output: Json;
  retryable?: boolean;
  retryAfterMs?: number;
}
/** A payload condition: a key path and exactly one operator, or a group (any or all of 1..8, nesting up to 4 levels). */
export type Condition = ({ path: string[] } & (
  | { equals: Json } | { notEquals: Json } | { in: Json[] } | { notIn: Json[] }
  | { gt: number | string } | { gte: number | string } | { lt: number | string } | { lte: number | string }
  | { exists: boolean } | { contains: Json } | { startsWith: string }
)) | { anyOf: Condition[] } | { allOf: Condition[] };
export class StepError extends Error {
  key: string;
  result: Json;
}
export class ContinueAsNew extends Error {
  workflowId: string;
}
/** A call that may or may not have taken effect; never repeated by Loom on its own. */
export class EffectUncertain extends StepError {
  result: { reason: "outcome_unknown"; idempotency_key: string | null };
  idempotencyKey: string | null;
}
export class UnresolvedEffect extends Error {
  key: string;
}
export type ReconcileAnswer = { completed: Json } | { failed: Json } | { notStarted: true } | null | undefined;
export class StepFailure extends Error {
  constructor(result?: Json);
  result: Json;
}

export interface Identity {
  workflow_id: string;
  attempt_id: string;
  claim_id: string;
}

export class Context {
  /** Answer queries named `name` from this attempt's live state while it runs. */
  onQuery(name: string, fn: (args: Json) => Json | Promise<Json>): void;
  readonly identity: Identity;
  readonly envelope: any;
  /** Aborted when Loom requests cancellation or the lease can no longer be renewed. */
  readonly signal: AbortSignal;
  readonly input: { workflow?: any; step?: any; dependencies?: any };
  readonly workflowInput: any;
  readonly attemptId: string;
  readonly generation: number;
  /** Set once a sleep, wait or join paused the step. */
  readonly yielded: string | null;
  /** Push only: when Loom stops waiting for this invocation. */
  deadlineUnixMs?: number;
  /** The schedule slot this run serves, or null. */
  readonly schedule: { schedule_id: string; occurrence_id: string; kind: "scheduled" | "manual" | "backfill"; scheduled_for_unix_ms?: number } | null;
  /** Milliseconds left before the invocation deadline, or Infinity. */
  readonly remainingMs: number;
  step<T extends Json>(
    key: string,
    effect: Effect,
    fn: (call: { idempotencyKey: string | null }) => T | Promise<T>,
    options?: {
      input?: Json;
      reconcile?: (call: { idempotencyKey: string | null }) => ReconcileAnswer | Promise<ReconcileAnswer>;
      /** Reuse a result another run recorded for the same input (read_only and billable only). */
      cache?: { ttlMs: number; name?: string };
      /** Hold the call while this circuit breaker is open: wait up to waitMs, then pause the step. */
      circuitBreaker?: string;
      /** In-worker wait for an open circuit breaker or a retry backoff (default 10000, at most 60000). */
      waitMs?: number;
      /** Check the completed result (input_schema subset of JSON Schema); a mismatch is recorded as a StepError. */
      outputSchema?: { [key: string]: Json };
      /** The call's own retries after it throws; not for uncertain_mutation. */
      retry?: { maxAttempts: number; initialDelayMs?: number; backoffFactor?: number; maxDelayMs?: number };
      /** This call's saga undo: run by the compensation run if the run fails, is cancelled or rejected. */
      compensate?: { operation: string; version: string; input?: Json };
    },
  ): Promise<T>;
  emit(channel: string, data: Json): Promise<number>;
  sleep(key: string, durationMs: number): Promise<void>;
  sleepUntil(key: string, until: Date | number): Promise<void>;
  /** Take units from a shared rate limiter; waits in the worker up to waitMs, then pauses the step. */
  rateLimit(
    key: string,
    limiter: string,
    options?: { units?: number; limitKey?: string; waitMs?: number },
  ): Promise<{ units: number; remaining: number }>;
  /** Refund or charge the difference between acquired and actually used units, once. */
  settleRateLimit(acquiredKey: string, usedUnits: number, options?: { key?: string }): Promise<{ delta: number }>;
  /** Score this run's result once (name, number value, optional comment). */
  score(key: string, name: string, value: number, options?: { comment?: string }): Promise<{ recorded: true }>;
  /** Read one key of a durable memory store in the run's scope, recorded so replays see the same value (revision 0: absent). */
  getMemory<T = Json>(key: string, store: string, memoryKey: string): Promise<{ value: T | null; revision: number }>;
  /** Write one key of a durable memory store once; a failed expectedRevision (0: must not exist) resolves written: false. */
  putMemory(key: string, store: string, memoryKey: string, value: Json, options?: { expectedRevision?: number; ttlMs?: number }): Promise<{ written: boolean; revision: number }>;
  /** List a store's keys by prefix, recorded; next continues (null: done). */
  listMemory<T = Json>(key: string, store: string, options?: { prefix?: string; after?: string; limit?: number }): Promise<{ entries: MemoryEntry<T>[]; next: string | null }>;
  deleteMemory(key: string, store: string, memoryKey: string, options?: { expectedRevision?: number }): Promise<{ deleted: boolean; revision: number }>;
  /** Read-modify-write with optimistic retries (entries key:get:n / key:put:n); fn must be deterministic. */
  updateMemory<T = Json>(key: string, store: string, memoryKey: string, fn: (value: T | null) => T | Promise<T>, options?: { maxTries?: number }): Promise<{ value: T; revision: number }>;
  log(level: "debug" | "info" | "warn" | "error", message: string, fields?: Record<string, Json>): Promise<number>;
  updateMetadata(updates: MetadataUpdate[]): Promise<Record<string, Json>>;
  setMetadata(key: string, value: Json): Promise<Record<string, Json>>;
  receive(key: string, options: { timeoutMs: number }): Promise<{ message_id: string; sequence: number; value: Json; sent_at_unix_ms: number } | null>;
  wait(key: string, signalName: string, timeoutMs: number, options?: { schema?: Json }): Promise<{ signalled: boolean; value: Json }>;
  respond(key: string, value: Json): Promise<void>;
  /** Wait for the first of several branches (signal, message or event), or the timeout ("timeout"). */
  waitAny(
    key: string,
    branches: Record<string, { signal: string; schema?: Json } | { message: true } | { event: string; match?: Condition[] } | { child: string }>,
    options: { timeoutMs: number },
  ): Promise<{ name: string; value: Json }>;
  createWaitpoint(key: string, signalName: string): Promise<{ token: string; url: string }>;
  /** Start a run of the same definition with `input` and end this handler. Never returns. */
  continueAsNew(input: Json, options?: { key?: string }): Promise<never>;
  waitForEvent(
    key: string,
    type: string,
    options: { match?: Condition[]; timeoutMs: number },
  ): Promise<{ received: boolean; event: { id: string; type: string; payload: Json } | null }>;
  /** With { detached: true }, a top-level run that outlives this one (not joinable). */
  spawn(key: string, name: string, input?: Json, options?: { detached?: boolean }): Promise<string>;
  /** Whether this step runs code patched under changeId (false for runs that went past it on old code). */
  patched(changeId: string): Promise<boolean>;
  /** Each item as its own journaled call key/i, at most concurrency (default 8) at once; results in order. */
  map<T, R>(key: string, items: Iterable<T>, fn: (item: T, info: { index: number; idempotencyKey: string | null }) => R | Promise<R>,
    options?: { effect?: Effect; concurrency?: number; settle?: boolean; failFast?: boolean; [option: string]: any }): Promise<R[] | Settled<R>[]>;
  /** Different journaled calls at once, { key: fn }. */
  parallel(calls: { [key: string]: (info: { idempotencyKey: string | null }) => any }, options?: { effect?: Effect; concurrency?: number; settle?: boolean; failFast?: boolean; [option: string]: any }): Promise<{ [key: string]: any }>;
  /** One child run of `name` per input, then wait for them all. */
  fanOut(key: string, name: string, inputs: Iterable<Json>): Promise<{ status: string; workflow_id: string; output: Json }[]>;
  /** Ask a person; resolves with their answer, or answered: false after timeoutMs (default 7 days). */
  ask(key: string, question: Json, options?: { answerSchema?: Json; timeoutMs?: number }): Promise<{ answered: boolean; answer: Json }>;
  join(key: string, spawnKeys: string[]): Promise<Record<string, { status: string; workflow_id: string; output: Json }>>;
}

/** A fault for the development server's failure test kit. */
export interface Fault {
  kind: "crash" | "outcome" | "lose_lease" | "partition";
  key?: string;
  at?: "before_call" | "after_call" | "after_commit";
  outcome?: "uncertain" | "failed";
  step?: string;
  workflow_id?: string;
  attempt?: number;
  times?: number;
  duration_ms?: number;
}

export interface CircuitBreaker {
  name: string;
  state: "closed" | "open" | "half_open";
  automatic_state: "closed" | "open" | "half_open";
  override: "auto" | "open" | "closed";
  recent_failures: number;
  probes_in_flight: number;
  opened_count: number;
  changed_at_unix_ms: number | null;
  opened_at_unix_ms?: number;
  retry_at_unix_ms?: number;
  config: { failure_threshold: number; window_ms: number; open_ms: number; max_open_ms: number; probes: number; probe_timeout_ms: number; when_open: "wait" | "fail" };
}

export interface RateLimiter {
  name: string;
  limit: number;
  period_ms: number;
  partition: "instance" | "tenant";
  max_keys: number;
  active_keys: number;
  buckets: { key: string | null; available: number; full_in_ms: number }[];
}

export class Result {
  constructor(output?: Json, receiptRef?: string | null);
  output: Json;
  receiptRef: string | null;
}

export type Handler = (ctx: Context) => Json | Result | void | Promise<Json | Result | void>;

/** Payload encryption: values go to Loom encrypted and come back decrypted. */
export interface Codec {
  encode(value: Json): Promise<Json>;
  decode(value: Json): Promise<Json>;
}

/**
 * AES-256-GCM codec (deterministic, keyed by kid for rotation). Keys are 32 bytes or
 * base64url; `current` names the key new values are encrypted with.
 */
export function aesGcmCodec(options: { keys: Record<string, Uint8Array | string>; current: string }): Codec;
export function isEncrypted(value: unknown): boolean;
export const plainCodec: Codec;
/** A store for offloaded values: bytes by SHA-256 hex key. */
export interface BlobStore { put(key: string, bytes: Uint8Array): Promise<void>; get(key: string): Promise<Uint8Array> }
/** Keep values larger than thresholdBytes (default 16 KiB) of JSON in `store`; Loom holds a reference. */
export function offloadingCodec(options: { store: BlobStore; thresholdBytes?: number; inner?: Codec; cacheEntries?: number }): Codec;
export function isOffloaded(value: unknown): boolean;
/** Offloaded values as files named by SHA-256 in `directory`. */
export function fileBlobStore(directory: string): BlobStore;

/** One run metadata update. */
export type MetadataUpdate = { op: "set"; key: string; value: Json } | { op: "delete"; key: string };

/** The completion body an attempt reports: { outcome, output, receipt_ref, ... }. */
export type Completion = { outcome: "completed" | "failed" | "uncertain" | "yielded"; output: Json; receipt_ref: string; [key: string]: Json };

/** Lifecycle hooks run for every attempt, by Worker and createPushHandler. */
export interface Hooks {
  /** Before the handler; throwing fails the attempt like the handler would. */
  onStart?: (ctx: Context) => unknown | Promise<unknown>;
  onSuccess?: (ctx: Context, output: Json) => unknown | Promise<unknown>;
  /** A failed or uncertain attempt (not necessarily a failed run). */
  onFailure?: (ctx: Context, completion: Completion) => unknown | Promise<unknown>;
  /** The attempt paused (sleep, wait, receive, join); the step resumes on a new one. */
  onWait?: (ctx: Context, completion: Completion) => unknown | Promise<unknown>;
  onComplete?: (ctx: Context, completion: Completion) => unknown | Promise<unknown>;
  /** Wrap onStart and the handler, outermost first. */
  middleware?: Array<(ctx: Context, next: () => Promise<unknown>) => Promise<unknown>>;
}

export interface WorkerOptions {
  hooks?: Hooks;
  /** Payload encryption for step values, outputs, child inputs and stream data. */
  codec?: Codec;
  name?: string;
  labels?: Record<string, string>;
  instance?: string;
  concurrency?: number;
  heartbeatMs?: number;
  logger?: Partial<Pick<Console, "info" | "warn" | "error">>;
}

export interface DiscoveredAttempt {
  workflow_id: string;
  attempt_id: string;
  operation: string;
  operation_version: string;
}

export class Worker {
  constructor(client: Client, handlers: Record<string, Record<string, Handler>>, options?: WorkerOptions);
  operations(): { operation: string; version: string }[];
  /** `waitMs`: an empty first page waits that long for an attempt to be queued. */
  discover(options?: { waitMs?: number; signal?: AbortSignal }): AsyncGenerator<DiscoveredAttempt, void>;
  runOnce(options?: { waitMs?: number; signal?: AbortSignal }): Promise<number>;
  /** Idle discovery waits up to `waitMs` (default 5000); `pollMs` applies to servers without waiting discovery. */
  run(options?: { signal?: AbortSignal; pollMs?: number; waitMs?: number }): Promise<void>;
  handle(item: DiscoveredAttempt): Promise<boolean>;
}

/** Run a handler for one attempt and map its result to a completion body. */
export function runHandler(handler: Handler, ctx: Context, logger?: WorkerOptions["logger"], hooks?: Hooks): Promise<Completion>;

export interface PushHandlerOptions {
  /** The endpoint secret configured in Loom: `whsec_` base64, raw string or bytes. */
  secret?: string | Uint8Array;
  /** Secrets accepted while rotating. */
  secrets?: Array<string | Uint8Array>;
  handlers: Record<string, Record<string, Handler>>;
  /** Maximum signature age in seconds (default 300). */
  toleranceS?: number;
  /** Pause before a new step when less than reserveMs is left (default true). */
  autoYield?: boolean;
  /** Time to keep in hand (default 10 % of the invocation, at least 5 s). */
  reserveMs?: number;
  /** The platform's waitUntil: answer 202 and complete in the background. */
  waitUntil?: (work: Promise<unknown>) => void;
  logger?: WorkerOptions["logger"];
  hooks?: Hooks;
  codec?: Codec;
  fetch?: typeof fetch;
}

/** A Fetch API handler for Loom push invocations. */
export function createPushHandler(options: PushHandlerOptions): (request: Request) => Promise<Response>;

/** Adapt a Fetch API handler to an AWS Lambda function URL event. */
export function toLambdaHandler(
  handle: (request: Request) => Promise<Response>,
): (event: any) => Promise<{ statusCode: number; headers: Record<string, string>; body: string }>;

/** Adapt a Fetch API handler to Node's `(req, res)`. */
/**
 * A codec endpoint for the dashboard: `POST .../decode` with `{ values }` returns the
 * decoded values, so the browser shows plaintext while keys stay with you.
 */
export function createCodecServer(options: {
  codec: Pick<Codec, "decode">;
  allowOrigin: string | string[];
  authorize?: (request: Request) => boolean | Promise<boolean>;
  maxValues?: number;
}): (request: Request) => Promise<Response>;
export function toNodeHandler(
  handle: (request: Request) => Promise<Response>,
): (req: import("node:http").IncomingMessage, res: import("node:http").ServerResponse) => Promise<void>;

export interface RunWatch {
  run: any | null;
  entries: { sequence: number; channel: string; data: Json; step_id?: string; attempt_id?: string; at_unix_ms: number }[];
  finished: boolean;
  error: Error | null;
}

/** Follow a run's snapshot and stream until it finishes (for user interfaces). */
export function watchRun(options: {
  url: string;
  runId: string;
  token: string | (() => string | Promise<string>);
  stream?: boolean;
  channels?: string[];
  pollMs?: number;
  onUpdate?: (state: RunWatch) => void;
  signal?: AbortSignal;
  fetch?: typeof fetch;
  codec?: any;
}): Promise<RunWatch>;

/** A replay check's report (see replay). */
export interface ReplayReport {
  status: "ok" | "diverged" | "crashed";
  divergences: { key: string | null; reason: string; recorded: { kind?: string; effect?: string } }[];
  completed: boolean;
  stoppedAt: string | null;
  requested: string[];
  result: any;
  stepStatus: string;
}
/** Replay a recorded step of a real run against the handler's current code, with no effects. */
export function replay(client: Client, runId: string, stepId: string, handler: (ctx: Context) => any,
  options?: { codec?: { encode(v: any): Promise<any>; decode(v: any): Promise<any> } }): Promise<ReplayReport>;

/** One item's outcome from map or parallel with settle: true. */
export type Settled<R> = { ok: true; value: R } | { ok: false; error: Json } | { ok: false; skipped: true };
