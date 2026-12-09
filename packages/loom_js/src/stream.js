// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Follow a Loom run's output stream. No dependencies; uses fetch, so it runs in
// browsers and Node 18+. Entries arrive in sequence order. After a network error
// the client reconnects and resumes after the last entry it delivered, so nothing
// is skipped or repeated. The stream shows progress; read the run for its result.

import { LoomError } from "./errors.js";

const DEFAULT_WAIT_MS = 20000;

/**
 * Async iterator over a run's stream entries, ending when the run finishes.
 *
 * options:
 *   url       Loom service base URL, or your own proxy that forwards to it.
 *   runId     Workflow ID.
 *   token     Bearer token (an application credential), or a function returning one.
 *   headers   Extra request headers, for example for a host proxy.
 *   after     Resume after this sequence (default 0).
 *   waitMs    Long-poll wait per request (default 20000, at most 25000).
 *   limit     Entries per request (default 100, at most 500).
 *   signal    AbortSignal to stop following.
 *   fetch     fetch implementation (defaults to globalThis.fetch).
 *
 * Each entry: { sequence, channel, data, step_id, attempt_id, at_unix_ms }.
 */
export async function* streamRun(options) {
  const { url, runId, token, headers = {}, waitMs = DEFAULT_WAIT_MS, limit = 100, signal } = options;
  const fetchImpl = options.fetch || globalThis.fetch;
  let after = options.after || 0;
  let failures = 0;
  const base = url.replace(/\/$/, "");

  while (!signal?.aborted) {
    const query = `after=${after}&limit=${limit}&wait_ms=${waitMs}`;
    const auth = typeof token === "function" ? await token() : token;
    let response;
    try {
      response = await fetchImpl(`${base}/v1/runs/${encodeURIComponent(runId)}/stream?${query}`, {
        headers: { accept: "application/json", ...(auth ? { authorization: `Bearer ${auth}` } : {}), ...headers },
        signal,
      });
    } catch (error) {
      if (signal?.aborted) return;
      failures += 1;
      await pause(Math.min(250 * 2 ** failures, 5000), signal);
      continue;
    }
    if (!response.ok) {
      const body = await response.json().catch(() => null);
      throw new LoomStreamError(response.status, body?.error?.code ?? null, body);
    }
    failures = 0;
    const page = await response.json();
    for (const entry of page.entries) {
      after = entry.sequence;
      yield entry;
    }
    after = page.next_after;
    if (page.complete) return;
  }
}

/**
 * Callback form of streamRun. Resolves with { after, workflowStatus } when the run
 * finishes, so the caller can then fetch the run's final result.
 */
export async function followRun(options) {
  let after = options.after || 0;
  for await (const entry of streamRun(options)) {
    after = entry.sequence;
    await options.onEntry?.(entry);
  }
  return { after, workflowStatus: await finalStatus(options) };
}

/** A stream request Loom answered with an error; also a LoomError. */
export class LoomStreamError extends LoomError {
  constructor(status, code, body = null) {
    super(status, code, body);
    this.name = "LoomStreamError";
    this.message = `Loom stream request failed: ${status} ${code ?? ""}`.trim();
  }
}

async function finalStatus({ url, runId, token, headers = {}, signal, fetch: fetchImpl = globalThis.fetch }) {
  const auth = typeof token === "function" ? await token() : token;
  const response = await fetchImpl(`${url.replace(/\/$/, "")}/v1/runs/${encodeURIComponent(runId)}`, {
    headers: { accept: "application/json", ...(auth ? { authorization: `Bearer ${auth}` } : {}), ...headers },
    signal,
  });
  return response.ok ? (await response.json()).status : null;
}

function pause(ms, signal) {
  return new Promise((resolve) => {
    const timer = setTimeout(resolve, ms);
    signal?.addEventListener("abort", () => { clearTimeout(timer); resolve(); }, { once: true });
  });
}
