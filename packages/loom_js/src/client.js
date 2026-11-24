// Authenticated JSON client for one Loom service URL. No dependencies; uses fetch.

import { LoomError, TransportError } from "./errors.js";
import { streamRun } from "./stream.js";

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
  constructor({ url, token, headers = {}, timeoutMs = 10000, retries = 3, fetch: fetchImpl } = {}) {
    if (!url) throw new TypeError("url is required");
    this.url = url.replace(/\/$/, "");
    this.token = token;
    this.headers = headers;
    this.timeoutMs = timeoutMs;
    this.retries = retries;
    this.fetch = fetchImpl || globalThis.fetch;
  }

  async request(method, path, body, { timeoutMs = this.timeoutMs } = {}) {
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
          signal: AbortSignal.timeout(timeoutMs),
        });
      } catch (error) {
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
  submit(body) {
    return this.post("/v1/runs", body);
  }

  /** Submit 1..100 runs in one call; each item is accepted or rejected independently, in order. */
  submitMany(runs) {
    return this.post("/v1/runs/bulk", { runs });
  }

  getRun(runId) {
    return this.get(`/v1/runs/${encodeURIComponent(runId)}`);
  }

  /** List runs; `query` holds list filters such as status, limit and cursor. */
  listRuns(query = {}) {
    const params = new URLSearchParams();
    for (const [key, value] of Object.entries(query)) {
      if (value === undefined || value === null) continue;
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
  sendMessage(runId, body) {
    return this.post(`/v1/runs/${encodeURIComponent(runId)}/messages`, body);
  }

  /** Deliver a signal: { command_id, expected_revision, step_id, signal_name, value }. */
  signal(runId, body) {
    return this.post(`/v1/runs/${encodeURIComponent(runId)}/signals`, body);
  }

  /** Cancel a run: { command_id, expected_revision, reason }. */
  cancel(runId, body) {
    return this.post(`/v1/runs/${encodeURIComponent(runId)}/cancel`, body);
  }

  /**
   * Send a synchronous request to a step waiting in code; resolves with its response.
   * Retrying the same requestId returns the same response. Rejects with LoomError
   * code `request_not_accepted` if the step is not waiting for `name`, and
   * `request_timeout` (504) if it did not answer in time.
   */
  async sendRequest(runId, { requestId, stepId, name, value, timeoutMs = 30000 }) {
    const reply = await this.post(
      `/v1/runs/${encodeURIComponent(runId)}/requests`,
      { request_id: requestId, step_id: stepId, name, value, timeout_ms: timeoutMs },
      { timeoutMs: Math.max(this.timeoutMs, timeoutMs + 5000) },
    );
    return reply.response;
  }

  /** Async iterator over a run's stream entries until the run finishes (see streamRun). */
  follow(runId, options = {}) {
    return streamRun({ url: this.url, token: this.token, headers: this.headers, fetch: this.fetch, runId, ...options });
  }
}

export function sleep(ms, signal) {
  return new Promise((resolve) => {
    if (signal?.aborted) return resolve();
    const timer = setTimeout(resolve, ms);
    signal?.addEventListener("abort", () => { clearTimeout(timer); resolve(); }, { once: true });
  });
}
