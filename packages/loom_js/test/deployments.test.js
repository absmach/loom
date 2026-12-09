// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Deploying workflows to a running dev server (set LOOM_DEV_URL; see scripts/check_python_worker.py).
import { test } from "node:test";
import assert from "node:assert/strict";
import { Client } from "../src/index.js";

const url = process.env.LOOM_DEV_URL;

test("a workflow is deployed, refused when changed, and retired", { skip: !url }, async () => {
  const client = new Client({ url, token: "dev" });
  const name = `js/${Math.random().toString(16).slice(2, 10)}`;
  const definition = (max_steps = 1) => ({
    schema_version: 1, name, definition_version: "1", policy_version: "1",
    limits: { max_steps, max_attempts: 1, max_duration_ms: 60000, max_output_bytes: 4096, max_cost_microunits: 0 },
    steps: [{ id: "ask", kind: "operation", dependencies: [], operation: "sdk.js", operation_version: "1", input: {} }],
  });
  const submit = (id) => client.submit({ command_id: id, host_run_id: id, workflow: name, version: "1", input: {} });

  const operations = { "sdk.js@1": { effect: "read_only" } };
  assert.equal((await client.deploy([definition()], { operations, dryRun: true })).deployed.length, 1);
  await assert.rejects(client.deployment(name, "1"), { status: 404 });
  assert.equal((await client.deploy([definition()], { operations })).deployed[0].name, name);
  assert.deepEqual((await client.deploy([definition()])).deployed, []);
  assert.equal((await client.deployment(name, "1")).definition.name, name);
  assert.ok((await client.deployments()).workflows.some((w) => w.name === name));
  await assert.rejects(client.deploy([definition(2)]), (error) => {
    assert.equal(error.code, "deployment_refused");
    assert.equal(error.body.error.problems[0].problem, "version_changed");
    return true;
  });
  assert.ok((await submit(`${name}-1`)).workflow_id);
  assert.equal((await client.retire([[name, "1"]])).retired[0].name, name);
  await assert.rejects(submit(`${name}-2`), { code: "unknown_workflow" });
});
