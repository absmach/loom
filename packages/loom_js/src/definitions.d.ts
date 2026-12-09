// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Type declarations for loom-sdk/definitions. Field names are workflow-v1 wire names.
import type { Client, Json } from "./index.js";

type After = string | string[];
type Fields = { [field: string]: any };
type Definition = Workflow | { [field: string]: Json };

export const DEFAULT_LIMITS: Readonly<{ max_steps: number; max_attempts: number; max_duration_ms: number;
  max_output_bytes: number; max_cost_microunits: number }>;

export class Workflow {
  constructor(name: string, definitionVersion: string, options?: { limits?: Partial<typeof DEFAULT_LIMITS> & { max_tokens?: number };
    policy_version?: string; description?: string; input_schema?: Json; [field: string]: any });
  readonly name: string;
  readonly definitionVersion: string;
  readonly filename: string;
  operation(id: string, operation: string, version: string, options?: { input?: Json; after?: After } & Fields): this;
  wait(id: string, signalName: string, timeoutMs: number, options?: { after?: After; on_timeout?: "fail" | "continue" } & Fields): this;
  sleep(id: string, durationMs: number, options?: { after?: After } & Fields): this;
  gate(id: string, policy: string, options?: { after?: After } & Fields): this;
  child(id: string, definition: Definition, options?: { input?: Json; after?: After } & Fields): this;
  map(id: string, over: { step: string; path: string[] }, definition: Definition, maxItems: number,
    options?: { after?: After; on_item_failure?: "fail" | "continue"; input?: Json } & Fields): this;
  loop(id: string, generate: { operation: string; operation_version: string; input: Json },
    verify: { operation: string; operation_version: string; input: Json }, maxIterations: number, maxNoProgress: number,
    options?: { after?: After } & Fields): this;
  service(id: string, service: string, options?: { after?: After } & Fields): this;
  /** The workflow-v1 definition; throws on duplicate IDs, unknown dependencies or cycles. */
  toDefinition(): { [field: string]: Json };
  toJSON(): { [field: string]: Json };
  save(directory: string): Promise<string>;
  validate(client: Client): Promise<{ valid: boolean; diagnostics: { code: string; path: string; message: string }[]; definition_digest?: string }>;
}

export function exportWorkflows(workflows: Iterable<Workflow>, directory: string,
  options?: { operations?: { [operation: string]: { effect?: string } } }): Promise<string[]>;
