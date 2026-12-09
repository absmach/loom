// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Optional browser check after `npm ci` in packages/loom_dashboard.
const { chromium } = require("../packages/loom_dashboard/node_modules/playwright");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

(async () => {
  const state = path.resolve(__dirname, "../.local/compose");
  const config = Object.fromEntries(fs.readFileSync(path.join(state, "compose.env"), "utf8")
    .trim().split("\n").map(line => line.split("=")));
  const browser = await chromium.launch({ headless: true,
    ...(process.env.CHROMIUM_PATH ? { executablePath: process.env.CHROMIUM_PATH } : {}) });
  try {
    const page = await browser.newPage();
    const errors = [];
    page.on("pageerror", error => errors.push(error.message));
    const user = fs.readFileSync(path.join(state, "access/users"), "utf8").split("\n")
      .find(line => line && !line.startsWith("#")).split(" ");
    await page.goto(`http://127.0.0.1:${config.LOOM_API_PORT}/loom/workflows`);
    await page.getByLabel("Your token").fill(user[2]);
    await page.getByRole("button", { name: "Sign in" }).click();
    await page.waitForSelector(".phx-connected");
    await page.locator("article, section, div", { hasText: "sample" }).first().waitFor();
    await page.goto(`http://127.0.0.1:${config.LOOM_API_PORT}/start?workflow=sample&version=1`);
    await page.getByRole("button", { name: "Start", exact: true }).click();
    await page.waitForURL(/\/loom\/runs\//);
    await page.waitForSelector("#action-approve", { timeout: 60000 });
    const runURL = page.url();
    await page.locator("#action-approve").click();
    await page.getByRole("button", { name: "Confirm approval", exact: true }).click();
    await page.waitForSelector(".loom-heading .status-completed");
    await page.reload();
    await page.waitForSelector(".phx-connected");
    await page.waitForSelector(".loom-heading .status-completed");
    assert.deepEqual(errors, []);
    const report = { result: "passed", run: runURL, sample_submission: true,
      worker_execution: true, approval: true, completed_after_reload: true };
    fs.writeFileSync(path.join(state, "browser-report.json"), JSON.stringify(report, null, 2) + "\n");
    console.log(JSON.stringify(report, null, 2));
  } finally {
    await browser.close();
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
