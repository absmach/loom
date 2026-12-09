// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Type declarations for loom-sdk/testing.
import type { Client, Context, Json } from "./index.js";

export type Handlers = { [operation: string]: { [version: string]: (ctx: Context) => any } };

export class TestEnv {
  constructor(options?: { url?: string; token?: string; workerToken?: string; codec?: any });
  readonly url: string;
  readonly client: Client;
  /** Submit a run and drive it until it finishes or waits for someone. */
  run(workflow: string, version: string, input?: Json, handlers?: Handlers,
    options?: { mocks?: { [key: string]: any }; timeoutMs?: number; [submit: string]: any }): Promise<TestRun>;
  advanceTime(ms: number): Promise<any>;
  injectFault(fault: { [field: string]: Json }): Promise<any>;
  clearFaults(): Promise<any>;
}

export class TestRun {
  readonly workflowId: string;
  /** How many times each journaled call's code really ran (mocked calls: 0). */
  readonly ran: { [key: string]: number };
  readonly snapshot: any;
  readonly status: string;
  readonly output: any;
  readonly questions: any[];
  step(stepId: string): any;
  journal(stepId: string): Promise<any[]>;
  events(): Promise<any[]>;
  signal(stepId: string, signalName: string, value?: Json): Promise<TestRun>;
  answer(stepId: string, answer: Json, options?: { key?: string }): Promise<TestRun>;
  resume(options?: { timeoutMs?: number }): Promise<TestRun>;
}
