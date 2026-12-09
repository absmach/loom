// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Workflow definitions built in code (no server needed).
import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { Workflow, exportWorkflows } from "../src/definitions.js";

const golden = JSON.parse(readFileSync(new URL("../../../scripts/fixtures/definitions/every_kind.json", import.meta.url), "utf8"));

function everyKind() {
  const leaf = new Workflow("leaf", "1").operation("echo", "leaf.echo", "1");
  return new Workflow("every-kind", "1", { description: "Every step kind, built the same way by each SDK.",
    input_schema: { type: "object" }, limits: { max_steps: 32 } })
    .operation("plan", "agent.plan", "1", { input: { n: 1 }, retry: { max_attempts: 3, initial_delay_ms: 100 },
      output_schema: { type: "object" }, timeout_ms: 60000,
      spawn: { max_children: 2, definitions: [{ name: "leaf", definition: leaf }] } })
    .gate("review", "default", { after: "plan" })
    .wait("approval", "approved", 3600000, { after: "review", on_timeout: "continue" })
    .sleep("nap", 1000, { after: "approval" })
    .child("sub", leaf, { input: { x: 1 }, after: "nap" })
    .map("each", { step: "plan", path: ["items"] }, leaf, 10, { after: "plan", on_item_failure: "continue" })
    .loop("refine", { operation: "agent.gen", operation_version: "1", input: {} },
      { operation: "agent.check", operation_version: "1", input: {} }, 3, 2, { after: "sub" })
    .operation("done", "agent.done", "1", { after: ["refine", "each", "approval"],
      run_if: { step: "approval", path: ["timed_out"], equals: false } });
}

test("the builder gives the shared definition every SDK gives", () => {
  assert.deepEqual(everyKind().toDefinition(), golden);
  assert.deepEqual(JSON.parse(JSON.stringify(everyKind())), golden);
});

test("ids, dependencies and cycles are checked", () => {
  assert.throws(() => new Workflow("w", "1").sleep("a", 1).sleep("a", 2), /already defined/);
  assert.throws(() => new Workflow("w", "1").sleep("a", 1, { after: "nope" }).toDefinition(), /unknown step/);
  assert.throws(() => new Workflow("w", "1").sleep("a", 1, { after: "b" }).sleep("b", 1, { after: "a" }).toDefinition(), /cycle/);
  assert.throws(() => new Workflow("w", "1").toDefinition(), /no steps/);
});

test("definitions are saved and exported, also by the loom-workflows command", async () => {
  const dir = mkdtempSync(join(tmpdir(), "loom-defs-"));
  const path = await everyKind().save(dir);
  assert.equal(path, join(dir, "every-kind-1.json"));
  assert.deepEqual(JSON.parse(readFileSync(path, "utf8")), golden);
  const paths = await exportWorkflows([everyKind()], dir, { operations: { "agent.plan@1": { effect: "billable" } } });
  assert.deepEqual(paths.map((p) => p.slice(dir.length + 1)), ["every-kind-1.json", "operations.json"]);
  await assert.rejects(exportWorkflows([everyKind(), everyKind()], dir), /two workflows/);

  const moduleDir = mkdtempSync(join(tmpdir(), "loom-mod-"));
  const definitions = fileURLToPath(new URL("../src/definitions.js", import.meta.url));
  writeFileSync(join(moduleDir, "workflows.mjs"),
    `import { Workflow } from ${JSON.stringify(definitions)};\nexport const nightly = new Workflow("nightly", "2").sleep("nap", 1000);\n`);
  const out = mkdtempSync(join(tmpdir(), "loom-out-"));
  const bin = fileURLToPath(new URL("../bin/loom-workflows.js", import.meta.url));
  const run = spawnSync(process.execPath, [bin, join(moduleDir, "workflows.mjs"), out], { encoding: "utf8" });
  assert.equal(run.status, 0, run.stderr);
  assert.deepEqual(readdirSync(out), ["nightly-2.json"]);
});
