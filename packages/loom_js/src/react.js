// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// React hooks over watchRun: follow a run live in a component.
//
//   const { run, entries, finished, error } = useRun(runId, { url, token });
//
// `token` is a run read token minted by your backend (client.createReadToken),
// never an application credential. React is a peer dependency of this entry point.

import { useEffect, useState } from "react";
import { watchRun } from "./realtime.js";

/**
 * The run's snapshot and, unless `stream: false`, its stream entries, updated live
 * until it finishes. Options are those of watchRun (url, token, channels, pollMs,
 * stream). A new runId or token starts a new watch.
 */
export function useRun(runId, options = {}) {
  const [state, setState] = useState({ run: null, entries: [], finished: false, error: null });
  const { url, token, stream = true, pollMs = 2000 } = options;
  const channels = options.channels?.join("\u0000");

  useEffect(() => {
    if (!runId || !url || !token) return undefined;
    const controller = new AbortController();
    setState({ run: null, entries: [], finished: false, error: null });
    watchRun({
      url, runId, token, stream, pollMs, channels: channels ? channels.split("\u0000") : undefined,
      fetch: options.fetch, codec: options.codec, signal: controller.signal,
      onUpdate: (next) => { if (!controller.signal.aborted) setState(next); },
    }).catch((error) => { if (!controller.signal.aborted) setState((s) => ({ ...s, error })); });
    return () => controller.abort();
    // options.fetch and options.codec are taken as of the first render.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [runId, url, token, stream, pollMs, channels]);

  return state;
}

/** Only the run's stream entries of `channels` (all when omitted), live. */
export function useRunStream(runId, options = {}) {
  const { entries, finished, error } = useRun(runId, options);
  return { entries, finished, error };
}
