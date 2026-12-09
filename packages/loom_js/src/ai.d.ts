// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Type declarations for loom-sdk/ai. Model and tool types are structural, so this
// adapter needs no dependency on the `ai` package.
import type { Context, Effect, EffectUncertain, Json } from "./index.js";

export interface JournalModelOptions {
  /** Journal effect of a model call (default "billable"). */
  effect?: Effect;
  /** Key prefix (default "model"); calls are keyed `${prefix}/${n}` in call order. */
  prefix?: string;
  /** Name calls yourself; keys must be stable across attempts. */
  key?: (n: number, params: unknown) => string;
  /** Keep raw request/response bodies in the record (default false). */
  keepRaw?: boolean;
  /** Shared rate limits each call takes units from first (see ctx.rateLimit). */
  rateLimit?: ModelRateLimit | ModelRateLimit[];
  /** Reuse a response another run recorded for the same model and parameters. */
  cache?: { ttlMs: number; name?: string };
  /** The instance's circuit breaker guarding the provider (see ctx.step). */
  circuitBreaker?: string;
}

export interface ModelRateLimit {
  limiter: string;
  /** Units to take before the call (default 1), or a function of the call params, such as estimateTokens. */
  units?: number | ((params: any) => number | Promise<number>);
  /** The limiter's bucket, such as a user or API key. */
  limitKey?: string | ((params: any) => string | Promise<string>);
  /** How long the worker waits for units before pausing the step (default 10,000 ms). */
  waitMs?: number;
  /** Correct the take afterwards: "tokens" uses the response's total tokens. */
  settle?: "tokens" | ((result: any) => number | null | Promise<number | null>);
}

/** Total tokens of an AI SDK usage object, or null when none was reported. */
export function totalTokens(usage: any): number | null;

/** About four characters per prompt token plus maxOutputTokens (or defaultOutput, 1024). */
export function estimateTokens(params: any, options?: { defaultOutput?: number }): number;

interface ModelLike {
  readonly specificationVersion: string;
  readonly provider: string;
  readonly modelId: string;
  doGenerate(options: any): PromiseLike<any>;
  doStream(options: any): PromiseLike<any>;
}

/** Wrap a language model so each doGenerate/doStream call is one journaled step. */
export function journaledModel<M extends ModelLike>(ctx: Context, model: M, options?: JournalModelOptions): M;

/** The same journaling as a middleware for `wrapLanguageModel({ model, middleware })`. */
export function journalMiddleware(
  ctx: Context,
  options?: JournalModelOptions & { specificationVersion?: string },
): {
  specificationVersion: any;
  wrapGenerate(options: { doGenerate: () => PromiseLike<any>; doStream: () => PromiseLike<any>; params: any; model: any }): Promise<any>;
  wrapStream(options: { doGenerate: () => PromiseLike<any>; doStream: () => PromiseLike<any>; params: any; model: any }): Promise<any>;
};

/** Journal each tool's execute under `tool/${name}/${toolCallId}`. */
export function journaledTools<T extends Record<string, any>>(
  ctx: Context,
  tools: T,
  options?: {
    effect?: Effect;
    effects?: Partial<Record<keyof T, Effect>>;
    reconcile?: Partial<Record<keyof T, (input: any, call: { idempotencyKey: string | null }) => unknown>>;
    onUncertain?: (error: EffectUncertain, name: keyof T, input: any) => unknown;
    /** Ask a person before these tools run: true, or a test on the call's input. */
    approval?: Partial<Record<keyof T, true | ((input: any) => boolean | Promise<boolean>)>>;
    /** How long to wait for an answer (default 7 days); no answer counts as declined. */
    approvalTimeoutMs?: number;
    onRejected?: (answer: ToolApproval, name: keyof T, input: any) => unknown;
  },
): T;

/** A person's answer to a tool approval question. */
export interface ToolApproval {
  approved: boolean;
  /** Run the tool with this input instead of the model's. */
  input?: Record<string, unknown>;
  reason?: string;
}

/** The answer schema Loom checks tool approvals against. */
export const TOOL_APPROVAL_SCHEMA: Record<string, unknown>;

/** The default tool result for a call a person declined or did not answer in time. */
export function rejectedToolResult(answer: ToolApproval): { loom_outcome: "rejected"; message: string; reason?: string };

/** The default tool result for a call that may or may not have taken effect. */
export function uncertainToolResult(error: EffectUncertain): {
  loom_outcome: "unknown";
  message: string;
  idempotency_key: string | null;
};

/** JSON-safe encoding used for records: Dates, bytes and URLs are tagged. */
export function encode(value: unknown): Json;
export function decode(value: Json): any;
