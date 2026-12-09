// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Run one worker until its handler kills the process (used by the kill demo).
import { Client, Worker } from "../src/index.js";
import { HANDLERS } from "./agent_handlers.js";

const worker = new Worker(new Client({ url: process.env.LOOM_URL, token: "worker" }), HANDLERS,
  { name: "doomed", logger: { info() {}, warn() {}, error() {} } });
const deadline = Date.now() + 30_000;
while (Date.now() < deadline) {
  await worker.runOnce();
  await new Promise((r) => setTimeout(r, 100));
}
process.exit(1); // the handler should have exited the process before this
