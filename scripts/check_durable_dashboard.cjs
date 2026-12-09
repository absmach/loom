// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// The durable server's dashboard in a real browser: signing in, live updates, starting
// and stopping a run, signing out, and losing access. Run by check_durable_server.py
// --browser, after `npm ci` in packages/loom_dashboard.
const { chromium } = require("../packages/loom_dashboard/node_modules/playwright");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const [url, usersFile, output] = process.argv.slice(2);
const users = () => fs.readFileSync(usersFile, "utf8").trim().split("\n").map(l => l.split(/\s+/));
const token = name => users().find(user => user[0] === name)[2];

(async () => {
  const browser = await chromium.launch({ headless: true,
    ...(process.env.CHROMIUM_PATH ? { executablePath: process.env.CHROMIUM_PATH } : {}) });
  const problems = [];
  const open = async () => {
    const context = await browser.newContext({ viewport: { width: 1360, height: 860 } });
    const page = await context.newPage();
    page.on("pageerror", error => problems.push(error.message));
    // Also what the content security policy refuses.
    page.on("console", m => m.type() === "error" && !/401|422|WebSocket|ERR_/.test(m.text()) && problems.push(m.text()));
    return page;
  };
  const shot = (page, name) => page.screenshot({ path: path.join(output, name + ".png") });
  const signIn = async (page, name) => {
    await page.getByLabel("Your token").fill(token(name));
    await page.getByRole("button", { name: "Sign in" }).click();
  };
  const live = page => page.waitForSelector("[data-phx-main].phx-connected");
  try {
    const milo = await open();
    await milo.goto(url + "/loom/workflows");
    assert.match(milo.url(), /\/sign-in\?to=/);
    await milo.getByLabel("Your token").fill("x".repeat(40));
    await milo.getByRole("button", { name: "Sign in" }).click();
    await milo.getByText("No user has this token.").waitFor();
    await shot(milo, "sign-in");
    await signIn(milo, "milo");
    await milo.waitForURL(/\/loom\/workflows/);
    await live(milo);
    await shot(milo, "workflows");

    await milo.getByRole("link", { name: "Start a run" }).first().click();
    await milo.waitForURL(/\/start\?/);
    await shot(milo, "start");
    await milo.locator("#input").fill("{");
    await milo.getByRole("button", { name: "Start", exact: true }).click();
    await milo.getByText("not valid JSON").waitFor();
    await milo.locator("#input").fill('{"name": "browser"}');
    await milo.getByRole("button", { name: "Start", exact: true }).click();
    await milo.waitForURL(/\/loom\/runs\//);
    await live(milo);
    const run = milo.url();
    await shot(milo, "run");

    // Someone else watches it, and sees it stop without loading the page again.
    const vera = await open();
    await vera.goto(run);
    await signIn(vera, "vera");
    await vera.waitForURL(/\/loom\/runs\//);
    await live(vera);
    assert.equal(await vera.locator("#action-cancel").count(), 0);
    await milo.locator("#action-cancel").click();
    await milo.locator("form[phx-submit=confirm_action] textarea, form[phx-submit=confirm_action] input[name*=reason]").first().fill("Only a check");
    await milo.locator("form[phx-submit=confirm_action] button[type=submit]").click();
    await vera.waitForSelector(".loom-heading .status-cancelled", { timeout: 10000 });

    for (const page of ["overview", "", "execution", "settings?settings_tab=data", "organization", "schedules", "webhooks", "storage"]) {
      await milo.goto(`${url}/loom/${page}`);
      await live(milo);
      await shot(milo, "page-" + (page.split("?")[0] || "runs"));
    }

    await milo.goto(url + "/loom/execution");
    await milo.locator(".loom-table tbody tr", { hasText: "agent.research" }).first().waitFor();
    // Only operators see what is stored.
    await milo.goto(url + "/loom/storage");
    await milo.getByText("has not authorized this view").waitFor();
    const ana = await open();
    await ana.goto(url + "/loom/storage");
    await signIn(ana, "ana");
    await ana.waitForSelector("#loom-storage");
    await shot(ana, "storage-operator");

    // A server that was killed: people are still signed in, and open pages recover.
    if (process.env.RESTART) {
      fs.writeFileSync(process.env.RESTART, "");
      // It is gone once the server was killed and is back.
      while (fs.existsSync(process.env.RESTART)) await milo.waitForTimeout(100);
      await vera.waitForFunction(() => document.querySelector("[data-phx-main].phx-connected"), null, { timeout: 60000 });
      assert.equal(vera.url(), run);
      await vera.waitForSelector(".loom-heading .status-cancelled");
    }

    // Signing out ends the other tab as well.
    await milo.goto(url + "/loom/overview");
    await live(milo);
    const tab = await milo.context().newPage();
    await tab.goto(url + "/loom");
    await live(tab);
    await milo.getByRole("button", { name: "Sign out" }).click();
    await milo.waitForURL(/\/sign-in/);
    await tab.waitForURL(/\/sign-in/, { timeout: 20000 });

    // So does losing one's line in the users file, within seconds.
    const content = fs.readFileSync(usersFile, "utf8");
    fs.writeFileSync(usersFile, content.split("\n").filter(l => !l.startsWith("vera ")).join("\n"));
    await vera.waitForURL(/\/sign-in/, { timeout: 10000 });
    fs.writeFileSync(usersFile, content);

    assert.deepEqual(problems, []);
    console.log(JSON.stringify({ result: "passed", run }));
  } finally {
    await browser.close();
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
