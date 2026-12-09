// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Vercel AI SDK adapter: journal model calls and tool executions inside a Loom
// worker handler, so a later attempt reuses completed calls instead of repeating
// (and paying for) them. No dependency on `ai`: the wrapped model implements the
// language model interface by delegation, and the middleware is a plain object.

import { EffectUncertain } from "./context.js";

const COUNTERS = new WeakMap();

/**
 * What a tool call that may or may not have taken effect returns to the model by
 * default, so the agent can decide (check, ask, or call again) instead of the run
 * stopping or the call repeating.
 */
export function uncertainToolResult(error) {
  return {
    loom_outcome: "unknown",
    message: "This tool call was interrupted and may or may not have taken effect. It was not repeated. "
      + "Check whether it happened before calling the tool again.",
    idempotency_key: error.idempotencyKey,
  };
}

/**
 * Wrap a language model so each doGenerate/doStream call is one journaled step.
 *
 *   const model = journaledModel(ctx, openai("gpt-5"));
 *   const { text } = await generateText({ model, tools: journaledTools(ctx, tools), prompt });
 *
 * options:
 *   effect     Journal effect of a model call (default "billable").
 *   prefix     Key prefix (default "model"); calls are keyed `${prefix}/${n}` in call order.
 *   key        (n, params) => key, to name calls yourself.
 *   keepRaw    Keep raw request/response bodies in the record (default false).
 *   rateLimit  One or a list of shared rate limits each call takes units from first:
 *              { limiter, units, limitKey, waitMs, settle }. `units` is a number or
 *              (params) => number (estimateTokens for a tokens limiter); `settle`
 *              "tokens" corrects the take by the response's total tokens, or
 *              (result) => units. Units are journaled with the call, so a replay
 *              takes none (see ctx.rateLimit).
 *   cache      { ttlMs, name? }: reuse a response another run in the same scope
 *              recorded for the same model and parameters (see ctx.step); for
 *              deterministic calls, such as temperature 0 or embeddings-like prompts.
 *   circuitBreaker  Name of the instance's circuit breaker guarding the provider:
 *              while it is open calls wait or pause the step (see ctx.step).
 */
export function journaledModel(ctx, model, options = {}) {
  const middleware = journalMiddleware(ctx, options);
  return {
    specificationVersion: model.specificationVersion,
    provider: model.provider,
    modelId: model.modelId,
    get supportedUrls() {
      return model.supportedUrls;
    },
    doGenerate: (params) => middleware.wrapGenerate({
      doGenerate: () => model.doGenerate(params), doStream: () => model.doStream(params), params, model,
    }),
    doStream: (params) => middleware.wrapStream({
      doGenerate: () => model.doGenerate(params), doStream: () => model.doStream(params), params, model,
    }),
  };
}

/** The same journaling as a middleware for `wrapLanguageModel({ model, middleware })`. */
export function journalMiddleware(ctx, { effect = "billable", prefix = "model", key, keepRaw = false, rateLimit, cache, circuitBreaker, specificationVersion = "v4" } = {}) {
  const stepOptions = (input) => ({ input, ...(cache ? { cache } : {}), ...(circuitBreaker ? { circuitBreaker } : {}) });
  const limits = rateLimit ? [rateLimit].flat() : [];
  const rateKey = (k, limit) => `${k}/rate/${limit.limiter}`;
  // Take every limit's units before the call (a long wait pauses the step).
  const acquire = async (k, params) => {
    for (const limit of limits) {
      const units = typeof limit.units === "function" ? await limit.units(params) : limit.units ?? 1;
      const limitKey = typeof limit.limitKey === "function" ? await limit.limitKey(params) : limit.limitKey;
      await ctx.rateLimit(rateKey(k, limit), limit.limiter, {
        units: Math.max(1, Math.ceil(units)), limitKey, ...(limit.waitMs === undefined ? {} : { waitMs: limit.waitMs }),
      });
    }
  };
  // Then correct each take by what the call used; recorded, so replays settle nothing new.
  const settle = async (k, result) => {
    for (const limit of limits) {
      if (!limit.settle) continue;
      const used = limit.settle === "tokens" ? totalTokens(result?.usage) : await limit.settle(result);
      if (typeof used === "number" && Number.isFinite(used)) await ctx.settleRateLimit(rateKey(k, limit), Math.max(0, Math.round(used)));
    }
  };

  const next = (params) => {
    const counters = COUNTERS.get(ctx) ?? new Map();
    COUNTERS.set(ctx, counters);
    const n = counters.get(prefix) ?? 0;
    counters.set(prefix, n + 1);
    return key ? key(n, params) : `${prefix}/${n}`;
  };

  return {
    specificationVersion,

    async wrapGenerate({ doGenerate, params, model }) {
      const k = next(params);
      const input = await callInput(model, params);
      await acquire(k, params);
      const recorded = await ctx.step(k, effect, async () => encode(trim(await doGenerate(), keepRaw)), stepOptions(input));
      const result = decode(recorded);
      await settle(k, result);
      return result;
    },

    async wrapStream({ doStream, params, model }) {
      const k = next(params);
      const input = await callInput(model, params);
      await acquire(k, params);
      let live = null;
      let resolveMeta;
      const meta = new Promise((resolve) => { resolveMeta = resolve; });
      const stream = new ReadableStream({
        start(controller) {
          ctx.step(k, effect, async () => {
            const result = await doStream();
            live = trim(result, keepRaw);
            resolveMeta(live);
            const parts = [];
            const reader = result.stream.getReader();
            for (;;) {
              const { done, value } = await reader.read();
              if (done) break;
              controller.enqueue(value);
              parts.push(value);
              // A provider error in the stream leaves the entry open: Loom decides recovery from the effect.
              if (value?.type === "error") throw value.error instanceof Error ? value.error : new Error(String(value.error));
            }
            return encode({ request: live.request, response: live.response, parts: compact(parts) });
          }, stepOptions(input)).then(async (recorded) => {
            const replay = decode(recorded);
            if (live === null) {
              resolveMeta(replay);
              for (const part of replay.parts) controller.enqueue(part);
            }
            await settle(k, { usage: replay.parts.findLast((p) => p?.type === "finish")?.usage });
            controller.close();
          }).catch((error) => {
            resolveMeta({});
            controller.error(error);
          });
        },
      });
      const { request, response } = await meta;
      return { stream, ...(request ? { request } : {}), ...(response ? { response } : {}) };
    },
  };
}

/** The answer a person gives to a tool approval question (Loom checks it). */
export const TOOL_APPROVAL_SCHEMA = {
  type: "object",
  required: ["approved"],
  properties: { approved: { type: "boolean" }, input: { type: "object" }, reason: { type: "string" } },
};

/**
 * What a tool call a person declined (or did not answer in time) returns to the
 * model by default, so the agent can go on without it.
 */
export function rejectedToolResult(answer) {
  return {
    loom_outcome: "rejected",
    message: "A person declined this tool call. It was not run.",
    ...(typeof answer?.reason === "string" ? { reason: answer.reason } : {}),
  };
}

/**
 * Journal each tool's execute under `tool/${name}/${toolCallId}`. The call ID comes
 * from the journaled model response, so it is the same on every attempt. Tools
 * without execute (client-side or provider-executed) are returned unchanged. A tool
 * returning an async iterable is recorded with its final value.
 *
 * options:
 *   effect     Default journal effect of a tool call (default "uncertain_mutation").
 *   effects    Per-tool effects, such as { search: "read_only" }.
 *   reconcile  Per-tool checks that settle a call a lost attempt left open:
 *              { sendEmail: (input, { idempotencyKey }) => ({ completed: result }) | null }.
 *   onUncertain (error, name, input) => tool result, for a call no check could settle
 *              (default uncertainToolResult: the model is told it may have happened).
 *              Throw from it to fail the step instead.
 *   approval   Per-tool approval by a person before the call runs: { refund: true } or
 *              { sendEmail: (input) => !input.to.endsWith("@example.com") } (decide from
 *              the input alone). The step asks (ctx.ask, key tool/<name>/<callId>/approval)
 *              with { tool, input, tool_call_id } and pauses without holding the worker;
 *              the answer ({ approved, input?, reason? }) is recorded, so the tool runs
 *              once with the approved (or edited) input, or never.
 *   approvalTimeoutMs  How long to wait for an answer (default 7 days); none counts as declined.
 *   onRejected (answer, name, input) => tool result for a declined call
 *              (default rejectedToolResult). Throw from it to fail the step instead.
 */
export function journaledTools(ctx, tools, {
  effect = "uncertain_mutation", effects = {}, reconcile = {}, onUncertain = uncertainToolResult,
  approval = {}, approvalTimeoutMs = 604_800_000, onRejected = rejectedToolResult,
} = {}) {
  return Object.fromEntries(Object.entries(tools).map(([name, tool]) => {
    if (typeof tool?.execute !== "function") return [name, tool];
    const execute = tool.execute;
    const rule = approval[name];
    // Loom asks instead: the AI SDK's own approval would stop the tool loop.
    const shaped = rule ? Object.fromEntries(Object.entries(tool).filter(([k]) => k !== "needsApproval")) : tool;
    const run = (input, options) => ctx.step(`tool/${name}/${options.toolCallId}`, effects[name] ?? effect, async ({ idempotencyKey } = {}) => {
      let value = await execute(input, {
        ...options, abortSignal: signal(options.abortSignal, ctx.signal), loomIdempotencyKey: idempotencyKey,
      });
      if (value != null && typeof value[Symbol.asyncIterator] === "function" && typeof value.then !== "function") {
        let last = null;
        for await (const item of value) last = item;
        value = last;
      }
      return encode(value);
    }, {
      input: encode(input ?? null),
      ...(reconcile[name] ? { reconcile: async (call) => encode(await reconcile[name](input, call)) } : {}),
    }).then(decode, (error) => {
      if (error instanceof EffectUncertain) return onUncertain(error, name, input);
      throw error;
    });
    return [name, {
      ...shaped,
      execute: async (input, options = {}) => {
        if (!rule || (rule !== true && !(await rule(input)))) return run(input, options);
        const { answered, answer } = await ctx.ask(`tool/${name}/${options.toolCallId}/approval`,
          { tool: name, input: input ?? null, tool_call_id: options.toolCallId },
          { answerSchema: TOOL_APPROVAL_SCHEMA, timeoutMs: approvalTimeoutMs });
        if (!answered) return onRejected({ approved: false, reason: "no answer in time" }, name, input);
        if (!answer.approved) return onRejected(answer, name, input);
        return run(answer.input ?? input, options);
      },
    }];
  }));
}

/**
 * Total tokens of an AI SDK usage object (`{ inputTokens, outputTokens, totalTokens }`,
 * or the v3 form with `{ total }` counts), or null when the provider reported none.
 */
export function totalTokens(usage) {
  if (!usage) return null;
  const count = (v) => (typeof v === "number" ? v : typeof v?.total === "number" ? v.total : null);
  const total = count(usage.totalTokens);
  if (total !== null) return total;
  const input = count(usage.inputTokens), output = count(usage.outputTokens);
  return input === null && output === null ? null : (input ?? 0) + (output ?? 0);
}

/**
 * A conservative token estimate for a model call, to take from a tokens limiter
 * before it: about four characters per prompt token, plus its maxOutputTokens
 * (or `defaultOutput`). Settle with "tokens" to correct it afterwards.
 */
export function estimateTokens(params, { defaultOutput = 1024 } = {}) {
  const prompt = JSON.stringify(params?.prompt ?? "");
  return Math.ceil(prompt.length / 4) + (params?.maxOutputTokens ?? defaultOutput);
}

// The journal input of a model call: a digest of everything that shapes its
// output, so a later attempt that asks something different fails with
// journal_divergence instead of reusing an unrelated answer.
async function callInput(model, params) {
  const { abortSignal, headers, ...shaping } = params ?? {};
  const canonical = JSON.stringify(sortKeys(encode({ provider: model?.provider, modelId: model?.modelId, ...shaping })));
  const bytes = new TextEncoder().encode(canonical);
  const digest = [...new Uint8Array(await globalThis.crypto.subtle.digest("SHA-256", bytes))]
    .map((b) => b.toString(16).padStart(2, "0")).join("");
  return { model: `${model?.provider ?? ""}/${model?.modelId ?? ""}`, params_sha256: digest };
}

function trim(result, keepRaw) {
  if (keepRaw) return result;
  const { stream, ...rest } = result;
  const out = { ...rest };
  if (out.request) out.request = without(out.request, "body");
  if (out.response) out.response = without(out.response, "body");
  return out;
}

const without = (object, field) => {
  const { [field]: _, ...rest } = object;
  return rest;
};

// Merge consecutive deltas of the same text or reasoning block before recording.
function compact(parts) {
  const out = [];
  for (const part of parts) {
    const last = out.at(-1);
    if (last && (part.type === "text-delta" || part.type === "reasoning-delta") && last.type === part.type &&
        last.id === part.id && !part.providerMetadata && !last.providerMetadata) {
      out[out.length - 1] = { ...last, delta: last.delta + part.delta };
    } else {
      out.push(part);
    }
  }
  return out;
}

function signal(a, b) {
  if (!a) return b;
  if (!b) return a;
  return typeof AbortSignal.any === "function" ? AbortSignal.any([a, b]) : a;
}

// JSON-safe encoding of the values the AI SDK uses: Dates, bytes and URLs are
// tagged and revived; undefined fields are dropped.
const TAG = "$loom";

export function encode(value) {
  if (value === undefined || value === null) return null;
  if (value instanceof Date) return { [TAG]: "date", value: value.toISOString() };
  if (value instanceof URL) return { [TAG]: "url", value: value.href };
  if (value instanceof Uint8Array) return { [TAG]: "bytes", value: toBase64(value) };
  if (value instanceof ArrayBuffer) return encode(new Uint8Array(value));
  if (Array.isArray(value)) return value.map((v) => (v === undefined ? null : encode(v)));
  if (typeof value === "object") {
    const out = {};
    for (const [k, v] of Object.entries(value)) if (v !== undefined && typeof v !== "function") out[k] = encode(v);
    return out;
  }
  if (typeof value === "bigint") return value.toString();
  if (typeof value === "number" && !Number.isFinite(value)) return null;
  return value;
}

export function decode(value) {
  if (Array.isArray(value)) return value.map(decode);
  if (value && typeof value === "object") {
    if (typeof value[TAG] === "string" && Object.keys(value).length === 2) {
      if (value[TAG] === "date") return new Date(value.value);
      if (value[TAG] === "url") return new URL(value.value);
      if (value[TAG] === "bytes") return Uint8Array.from(atob(value.value), (c) => c.charCodeAt(0));
    }
    return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, decode(v)]));
  }
  return value;
}

function toBase64(bytes) {
  let binary = "";
  for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(binary);
}

function sortKeys(value) {
  if (Array.isArray(value)) return value.map(sortKeys);
  if (value && typeof value === "object") {
    return Object.fromEntries(Object.keys(value).sort().map((k) => [k, sortKeys(value[k])]));
  }
  return value;
}
