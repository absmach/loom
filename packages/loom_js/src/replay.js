// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Replay checking: run a handler's current code against a recorded step of a
// real run, with no effects, before deploying a change to it. Every journal
// request the code makes is answered from what the run recorded, normalized and
// digested by Loom as a real attempt's request would be. Nothing runs for real
// and nothing is written.
import { plainCodec } from "./codec.js";
import { ContinueAsNew, Failed } from "./context.js";
import { contextFor } from "./worker.js";

const IDENTITY = new Set(["workflow_id", "attempt_id", "claim_id"]);

class Stop extends Error {
  constructor(answer) {
    super(answer.reason);
    this.answer = answer;
  }
}

/**
 * Replay step `stepId` of run `runId` against `handler(ctx)`. Resolves with a
 * report: `status` ("ok", "diverged" or "crashed"), `divergences` (each { key,
 * reason, recorded }, reason input_changed, kind_changed, effect_changed,
 * not_recorded or not_requested), `completed` (the handler returned, or
 * continued as a new run: `result` is then { continued_as: id }),
 * `stoppedAt` (the key where the recording ended), `requested` keys, the
 * handler's `result` (or the error when it crashed) and the step's recorded
 * `stepStatus`. `client` is a Client with read access to the run.
 */
export async function replay(client, runId, stepId, handler, { codec = plainCodec } = {}) {
  const base = `/v1/runs/${encodeURIComponent(runId)}/steps/${encodeURIComponent(stepId)}`;
  const bundle = await client.get(`${base}/replay`);
  const requested = [];
  // Stands in for Loom inside the replayed attempt: journal requests go to the
  // run's replay check; stream and metadata writes are dropped.
  const fake = {
    async post(path, body) {
      if (path === "/v1/worker/journal_begin") {
        const request = Object.fromEntries(Object.entries(body).filter(([k]) => !IDENTITY.has(k)));
        const answer = await client.post(`${base}/replay-check`, { requested: [...requested], request });
        if (answer.state === "stop") throw new Stop(answer);
        requested.push(request.key);
        return answer;
      }
      if (path === "/v1/worker/stream_emit") return { sequence: 0 };
      if (path === "/v1/worker/metadata") return { metadata: {} };
      throw new Stop({ state: "stop", reason: "diverged",
        divergence: { key: body.key ?? null, reason: `unexpected_${path.split("/").pop()}`, recorded: {} } });
    },
  };
  const { envelope } = bundle;
  const identity = { workflow_id: envelope.workflow_id, attempt_id: envelope.attempt_id, claim_id: "replay" };
  const ctx = await contextFor(fake, identity, envelope, codec);
  const report = { status: "ok", divergences: [], completed: false, stoppedAt: null, requested, result: null,
    stepStatus: bundle.step_status };
  let result;
  try {
    result = await handler(ctx);
  } catch (error) {
    // Code that catches errors must rethrow this one, as it does a Yield.
    const stop = error instanceof Stop ? error : null;
    if (stop) {
      if (stop.answer.reason === "frontier") return { ...report, stoppedAt: stop.answer.key ?? null };
      return { ...report, status: "diverged", divergences: [stop.answer.divergence], stoppedAt: stop.answer.divergence.key };
    }
    if (error instanceof Failed) result = { failed: error.output };
    // The step completes as the run continues, with this output.
    else if (error instanceof ContinueAsNew) result = { continued_as: error.workflowId };
    else return { ...report, status: "crashed", result: error?.stack ?? String(error) };
  }
  const done = await client.post(`${base}/replay-check`, { requested: [...requested], done: true });
  return { ...report, status: done.status, divergences: done.divergences, completed: true, result: result ?? null };
}
