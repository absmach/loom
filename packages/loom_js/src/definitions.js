// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Workflow definitions in code: build a workflow-v1 definition next to its
// handlers, check it, and write the JSON a Loom host or dev server loads.
//
//   import { Workflow } from "loom-sdk/definitions";
//   export const research = new Workflow("research", "1", { input_schema: { type: "object" } })
//     .operation("plan", "agent.plan", "1", { retry: { max_attempts: 3 } })
//     .wait("approval", "approved", 86_400_000, { after: "plan", on_timeout: "continue" })
//     .operation("write", "agent.write", "1", { after: "approval" });
//   await research.save("workflows/");              // workflows/research-1.json
//   const report = await research.validate(client);  // the server's checks
//
// Each step method takes the step's ID first and an options object last: `after`
// (a step ID or a list) for dependencies, `input` where the kind has one, and any
// other workflow-v1 field of that step kind under its wire name (run_if, retry,
// output_schema, timeout_ms, placement, ...). Nested definitions (child, map, an
// operation's spawn) may be Workflow objects. Definitions are deployment
// configuration: Loom loads them at startup and never accepts them over its API.
// `loom-workflows MODULE DIR` writes every Workflow a module exports.

/** Limits used when a definition sets none; `limits` overrides any of them. */
export const DEFAULT_LIMITS = Object.freeze({ max_steps: 64, max_attempts: 3, max_duration_ms: 86_400_000,
  max_output_bytes: 65_536, max_cost_microunits: 0 });

export class Workflow {
  /** `options`: limits, policy_version, and the other top-level fields (description, input_schema, flow, cancel_on, on_failure, ...). */
  constructor(name, definitionVersion, { limits, policy_version: policyVersion = "1", ...options } = {}) {
    this.name = name;
    this.definitionVersion = definitionVersion;
    this.policyVersion = policyVersion;
    this.limits = { ...DEFAULT_LIMITS, ...(limits ?? {}) };
    this.options = options;
    this.steps = [];
  }

  /** Run a registered operation (a worker's handler). */
  operation(id, operation, version, { input = {}, after, ...options } = {}) {
    return this.#step(id, "operation", after, { operation, operation_version: version, input, ...options });
  }

  /** Wait for a signal (on_timeout: "continue" outputs { timed_out: true }). */
  wait(id, signalName, timeoutMs, { after, ...options } = {}) {
    return this.#step(id, "wait", after, { signal_name: signalName, timeout_ms: timeoutMs, ...options });
  }

  /** Pause without a worker. */
  sleep(id, durationMs, { after, ...options } = {}) {
    return this.#step(id, "sleep", after, { duration_ms: durationMs, ...options });
  }

  /** An approval gate decided by an authorized reviewer under the named policy. */
  gate(id, policy, { after, ...options } = {}) {
    return this.#step(id, "gate", after, { policy, ...options });
  }

  /** Run another definition as a child run and wait for it. */
  child(id, definition, { input = {}, after, ...options } = {}) {
    return this.#step(id, "child", after, { definition, input, ...options });
  }

  /** Run `definition` once per item of a list (`over`: { step, path }). */
  map(id, over, definition, maxItems, { after, ...options } = {}) {
    return this.#step(id, "map", after, { over, definition, max_items: maxItems, ...options });
  }

  /** Generate and verify until the verifier is satisfied. */
  loop(id, generate, verify, maxIterations, maxNoProgress, { after, ...options } = {}) {
    return this.#step(id, "loop", after, { generate, verify, max_iterations: maxIterations,
      max_no_progress: maxNoProgress, ...options });
  }

  /** Call a workflow another team exposes as a service. */
  service(id, service, { after, ...options } = {}) {
    return this.#step(id, "service", after, { service, ...options });
  }

  #step(id, kind, after, fields) {
    if (this.steps.some((s) => s.id === id)) throw new Error(`step ${JSON.stringify(id)} is already defined`);
    const dependencies = after === undefined || after === null ? [] : (typeof after === "string" ? [after] : [...after]);
    const defined = Object.fromEntries(Object.entries(fields).filter(([, v]) => v !== undefined && v !== null));
    this.steps.push({ id, kind, dependencies, ...defined });
    return this;
  }

  /** The workflow-v1 definition. Checks step IDs and dependencies; the server checks the rest (validate). */
  toDefinition() {
    if (this.steps.length === 0) throw new Error(`workflow ${JSON.stringify(this.name)} has no steps`);
    const ids = new Set(this.steps.map((s) => s.id));
    for (const step of this.steps) {
      for (const dep of step.dependencies) {
        if (!ids.has(dep)) throw new Error(`step ${JSON.stringify(step.id)} depends on unknown step ${JSON.stringify(dep)}`);
      }
    }
    acyclic(this.steps);
    const options = Object.fromEntries(Object.entries(this.options).filter(([, v]) => v !== undefined && v !== null));
    return plain({ schema_version: 1, name: this.name, definition_version: this.definitionVersion,
      policy_version: this.policyVersion, limits: { ...this.limits }, ...options, steps: this.steps });
  }

  /** JSON.stringify(workflow) gives the definition. */
  toJSON() { return this.toDefinition(); }

  get filename() { return `${safe(this.name)}-${safe(this.definitionVersion)}.json`; }

  /** Write the definition to `directory` as `<name>-<version>.json`; resolves with the path. */
  async save(directory) {
    const { mkdir, writeFile } = await import("node:fs/promises");
    const { join } = await import("node:path");
    await mkdir(directory, { recursive: true });
    const path = join(directory, this.filename);
    await writeFile(path, `${JSON.stringify(sorted(this.toDefinition()), null, 2)}\n`);
    return path;
  }

  /** The server's validation report ({ valid, diagnostics, definition_digest }). */
  validate(client) {
    return client.post("/v1/authoring/validate", { definition: this.toDefinition() });
  }
}

/** Write every workflow to `directory`; `operations` becomes the dev server's operations.json. */
export async function exportWorkflows(workflows, directory, { operations } = {}) {
  const seen = new Set();
  const paths = [];
  for (const workflow of workflows) {
    if (seen.has(workflow.filename)) throw new Error(`two workflows are ${workflow.name}@${workflow.definitionVersion}`);
    seen.add(workflow.filename);
    paths.push(await workflow.save(directory));
  }
  if (operations) {
    const { writeFile } = await import("node:fs/promises");
    const { join } = await import("node:path");
    const path = join(directory, "operations.json");
    await writeFile(path, `${JSON.stringify(sorted(operations), null, 2)}\n`);
    paths.push(path);
  }
  return paths;
}

function plain(value) {
  if (value instanceof Workflow) return value.toDefinition();
  if (Array.isArray(value)) return value.map(plain);
  if (value !== null && typeof value === "object") return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, plain(v)]));
  return value;
}

function sorted(value) {
  if (Array.isArray(value)) return value.map(sorted);
  if (value !== null && typeof value === "object") {
    return Object.fromEntries(Object.keys(value).sort().map((k) => [k, sorted(value[k])]));
  }
  return value;
}

function acyclic(steps) {
  const deps = new Map(steps.map((s) => [s.id, s.dependencies]));
  const state = new Map();
  const visit = (node, path) => {
    if (state.get(node) === 2) return;
    if (state.get(node) === 1) throw new Error(`steps depend on each other in a cycle: ${[...path, node].join(" -> ")}`);
    state.set(node, 1);
    for (const dep of deps.get(node)) visit(dep, [...path, node]);
    state.set(node, 2);
  };
  for (const id of deps.keys()) visit(id, []);
}

const safe = (text) => String(text).replace(/[^A-Za-z0-9._-]/g, "_");
