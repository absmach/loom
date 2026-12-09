// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Follow one run live, for user interfaces: its snapshot (status, steps, output)
// and its output stream, from a browser with a run read token. No dependencies;
// loom-sdk/react wraps this in hooks.

import { Client } from "./client.js";
import { streamRun } from "./stream.js";

const FINISHED = ["completed", "failed", "cancelled", "rejected"];

/**
 * Watch a run until it finishes or `signal` aborts.
 *
 * options:
 *   url        Loom service base URL.
 *   runId      Workflow ID.
 *   token      A run read token (client.createReadToken on your backend), or a
 *              function returning one.
 *   stream     Also follow the output stream (default true).
 *   channels   Only deliver stream entries of these channels.
 *   pollMs     How often the snapshot is refreshed while running (default 2000).
 *   onUpdate   ({ run, entries, finished, error }) on every change.
 *   signal, fetch, codec  As for Client.
 *
 * Resolves with the last state once the run has finished.
 */
export async function watchRun(options) {
  const { url, runId, token, stream = true, channels, pollMs = 2000, onUpdate, signal } = options;
  const client = new Client({ url, token, fetch: options.fetch, codec: options.codec, retries: 2 });
  const state = { run: null, entries: [], finished: false, error: null };
  const publish = () => onUpdate?.({ ...state, entries: state.entries });

  const refresh = async () => {
    try {
      state.run = await client.get(runId);
      state.error = null;
      state.finished = FINISHED.includes(state.run.status);
    } catch (error) {
      if (signal?.aborted) return;
      state.error = error;
      // A missing or forbidden run will not appear later.
      if (error?.status === 403 || error?.status === 404 || error?.status === 401) state.finished = true;
    }
    publish();
  };

  const follow = async () => {
    if (!stream) return;
    try {
      for await (const entry of streamRun({ url, runId, token, signal, fetch: options.fetch })) {
        if (channels && !channels.includes(entry.channel)) continue;
        state.entries = [...state.entries, { ...entry, data: await client.codec.decode(entry.data) }];
        publish();
      }
    } catch (error) {
      if (!signal?.aborted) { state.error = error; publish(); }
    }
  };

  const poll = async () => {
    await refresh();
    while (!state.finished && !signal?.aborted) {
      await pause(pollMs, signal);
      if (!signal?.aborted) await refresh();
    }
  };

  await Promise.all([poll(), follow().then(() => (signal?.aborted ? null : refresh()))]);
  return { ...state };
}

function pause(ms, signal) {
  return new Promise((resolve) => {
    const timer = setTimeout(resolve, ms);
    signal?.addEventListener("abort", () => { clearTimeout(timer); resolve(); }, { once: true });
  });
}
