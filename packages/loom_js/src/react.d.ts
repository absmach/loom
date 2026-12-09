// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Type declarations for loom-sdk/react (React is a peer dependency).
import type { RunWatch } from "./index.js";

export interface UseRunOptions {
  url: string;
  /** A run read token minted by your backend (client.createReadToken). */
  token: string;
  stream?: boolean;
  channels?: string[];
  pollMs?: number;
  fetch?: typeof fetch;
  codec?: any;
}

/** The run's snapshot and stream entries, updated live until it finishes. */
export function useRun(runId: string | null | undefined, options: UseRunOptions): RunWatch;

/** Only the run's stream entries, live. */
export function useRunStream(runId: string | null | undefined, options: UseRunOptions): Pick<RunWatch, "entries" | "finished" | "error">;
