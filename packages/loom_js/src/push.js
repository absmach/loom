// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Serve Loom push invocations from an HTTP function: verify the Standard Webhooks
// signature, run the handler for the attempt, and answer with its completion.

import { Client } from "./client.js";
import { contextFor, runHandler } from "./worker.js";

/**
 * A Fetch API handler, `(Request) => Promise<Response>`, for Vercel, Cloudflare
 * Workers, Deno, Bun or a Next.js route handler. Handlers are the same functions a
 * Worker runs: { [operation]: { [version]: handler } }.
 *
 * options:
 *   secret      The endpoint secret configured in Loom (`whsec_` base64 or raw),
 *               or `secrets`, a list accepted while rotating.
 *   handlers    Handlers by operation and version.
 *   toleranceS  Maximum signature age in seconds (default 300).
 *   autoYield   Pause before a new step when less than `reserveMs` is left before
 *               the invocation deadline, so Loom invokes the function again with
 *               the journal so far instead of the platform killing it mid-call
 *               (default true).
 *   reserveMs   Time to keep in hand (default 10 % of the invocation, at least 5 s).
 *   waitUntil   The platform's waitUntil (Vercel, Cloudflare): answer 202 at once
 *               and complete the attempt in the background with the attempt token.
 *   logger      { error } (default console).
 *   fetch       fetch used for journal calls back to Loom.
 *
 * The function calls back to Loom (the request's callback_url) with an attempt
 * token that only reaches this attempt's journal, stream and completion.
 */
export function createPushHandler({
  secret, secrets, handlers, toleranceS = 300, logger = console, fetch: fetchImpl, autoYield = true, reserveMs, waitUntil,
  hooks = {}, codec,
} = {}) {
  const keys = [...(secrets ?? []), ...(secret ? [secret] : [])].map(secretBytes);
  if (keys.length === 0) throw new TypeError("secret is required");
  if (!handlers || Object.keys(handlers).length === 0) throw new TypeError("register at least one handler");

  return async function handle(request) {
    if (request.method !== "POST") return reply(405, { error: "method_not_allowed" });
    const body = await request.text();
    const id = request.headers.get("webhook-id");
    const timestamp = request.headers.get("webhook-timestamp");
    const signatures = (request.headers.get("webhook-signature") ?? "").split(" ");
    if (!id || !timestamp || !(await verify(keys, id, timestamp, body, signatures, toleranceS))) {
      return reply(401, { error: "invalid_signature" });
    }
    let invocation;
    try {
      invocation = JSON.parse(body);
    } catch {
      return reply(400, { error: "invalid_body" });
    }
    const { envelope, identity, token, callback_url: url } = invocation;
    const handler = handlers[envelope?.operation]?.[envelope?.operation_version];
    if (typeof handler !== "function") {
      return reply(200, { outcome: "failed", output: { reason: "no_handler" }, receipt_ref: "loom-js:no-handler", retryable: false });
    }
    const client = new Client({ url, token, fetch: fetchImpl });
    const ctx = await contextFor(client, identity, envelope, codec);
    ctx.deadlineUnixMs = invocation.deadline_unix_ms;
    if (autoYield && Number.isFinite(ctx.deadlineUnixMs)) {
      const reserve = reserveMs ?? Math.max(5000, (ctx.deadlineUnixMs - Date.now()) / 10);
      ctx.beforeStep = async () => {
        if (ctx.remainingMs < reserve) await ctx.sleep(`loom:continue/${ctx.attemptId}`, 1);
      };
    }
    if (typeof waitUntil === "function") {
      const work = runHandler(handler, ctx, logger, hooks)
        .then((completion) => client.post("/v1/worker/complete", { ...identity, ...completion }))
        .catch((error) => logger.error?.(`push completion for ${identity?.attempt_id} failed:`, error));
      waitUntil(work);
      return reply(202, { accepted: true });
    }
    return reply(200, await runHandler(handler, ctx, logger, hooks));
  };
}

/**
 * Adapt a Fetch API handler to Node's `(req, res)`, for `http.createServer` or
 * Express. Reads the raw body itself, so mount it before any JSON body parser.
 */
export function toNodeHandler(handle) {
  return async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const headers = new Headers();
    for (const [k, v] of Object.entries(req.headers)) if (v !== undefined) headers.set(k, Array.isArray(v) ? v.join(", ") : v);
    const response = await handle(new Request(`http://localhost${req.url}`, {
      method: req.method, headers, body: req.method === "GET" || req.method === "HEAD" ? undefined : Buffer.concat(chunks),
    }));
    res.writeHead(response.status, Object.fromEntries(response.headers));
    res.end(Buffer.from(await response.arrayBuffer()));
  };
}

/**
 * Adapt a Fetch API handler to an AWS Lambda function URL (or API Gateway HTTP
 * API v2) event: `export const handler = toLambdaHandler(createPushHandler(...))`.
 */
export function toLambdaHandler(handle) {
  return async (event) => {
    const method = event?.requestContext?.http?.method ?? "GET";
    const raw = event?.body ?? "";
    const body = event?.isBase64Encoded ? Uint8Array.from(atob(raw), (c) => c.charCodeAt(0)) : raw;
    const query = event?.rawQueryString ? `?${event.rawQueryString}` : "";
    const response = await handle(new Request(`https://lambda.local${event?.rawPath ?? "/"}${query}`, {
      method, headers: new Headers(event?.headers ?? {}), body: method === "GET" || method === "HEAD" ? undefined : body,
    }));
    return { statusCode: response.status, headers: Object.fromEntries(response.headers), body: await response.text() };
  };
}

function reply(status, value) {
  return new Response(JSON.stringify(value), { status, headers: { "content-type": "application/json" } });
}

function secretBytes(secret) {
  if (secret instanceof Uint8Array) return secret;
  if (typeof secret === "string" && secret.startsWith("whsec_")) {
    return Uint8Array.from(atob(secret.slice(6)), (c) => c.charCodeAt(0));
  }
  if (typeof secret === "string" && secret.length > 0) return new TextEncoder().encode(secret);
  throw new TypeError("secret must be a non-empty string or bytes");
}

async function verify(keys, id, timestamp, body, signatures, toleranceS) {
  const ts = Number(timestamp);
  if (!Number.isInteger(ts) || Math.abs(Date.now() / 1000 - ts) > toleranceS) return false;
  const offered = signatures.filter((s) => s.startsWith("v1,")).map((s) => s.slice(3));
  const message = new TextEncoder().encode(`${id}.${timestamp}.${body}`);
  for (const key of keys) {
    const hmac = await crypto.subtle.importKey("raw", key, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
    const expected = base64(new Uint8Array(await crypto.subtle.sign("HMAC", hmac, message)));
    if (offered.some((sig) => equal(sig, expected))) return true;
  }
  return false;
}

function base64(bytes) {
  let binary = "";
  for (const b of bytes) binary += String.fromCharCode(b);
  return btoa(binary);
}

function equal(a, b) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}
