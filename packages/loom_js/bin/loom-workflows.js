#!/usr/bin/env node
// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// loom-workflows MODULE DIR: write every Workflow the module exports to DIR.
import { pathToFileURL } from "node:url";
import { resolve } from "node:path";
import { Workflow, exportWorkflows } from "../src/definitions.js";

const [modulePath, directory] = process.argv.slice(2);
if (!modulePath || !directory) {
  console.error("usage: loom-workflows MODULE DIR");
  process.exit(2);
}
const module = await import(pathToFileURL(resolve(modulePath)).href);
const workflows = Object.values(module).filter((v) => v instanceof Workflow);
if (workflows.length === 0) {
  console.error(`${modulePath} exports no Workflow`);
  process.exit(1);
}
for (const path of await exportWorkflows(workflows, directory)) console.log(path);
