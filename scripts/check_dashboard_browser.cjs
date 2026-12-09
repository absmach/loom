// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Run from packages/loom_dashboard after npm ci and starting the fixture host.
const {
  chromium,
} = require("../packages/loom_dashboard/node_modules/playwright");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const crypto = require("node:crypto");
(async () => {
  const browser = await chromium.launch({
    headless: true,
    ...(process.env.CHROMIUM_PATH
      ? { executablePath: process.env.CHROMIUM_PATH }
      : {}),
  });
  const base = process.env.LOOM_DASHBOARD_URL || "http://127.0.0.1:4105";
  const output = process.env.LOOM_SCREENSHOTS || "/tmp/loom-dashboard";
  const errors = [];
  let page;
  try {
    const context = await browser.newContext({
      viewport: { width: 1440, height: 1080 },
    });
    page = await context.newPage();
    // Static HTML can render before LiveView reconnects, especially with SQL reads.
    // Wait for the live session before sending interactions after full navigation.
    const visit = async url => {
      await page.goto(url);
      await page.waitForSelector(".phx-connected");
    };
    const startSampleRun = async () => {
      await visit(base + "/loom?workspace=studio");
      await page.getByRole("button", {name: "Start a sample run", exact: true}).click();
    };
    const reload = async () => {
      await page.reload();
      await page.waitForSelector(".phx-connected");
    };
    const switchWorkspace = async target => {
      const selector = page.getByLabel("Workspace", {exact: true});
      if (!await selector.isVisible()) await page.getByRole("button", {name: "Open navigation", exact: true}).click();
      await selector.selectOption(target);
    };
    const switchView = async view => {
      if (new URL(page.url()).pathname.endsWith("/execution")) {
        await page.locator("#execution-back-runs").click();
        await page.waitForSelector("#runs-view-all[aria-current='page']");
      }
      if (await page.locator('#usage-runs-back').count()) await page.locator('#usage-runs-back').click();
      if (['usage', 'execution'].includes(view)) {
        // Retained collection URLs still carry the exact cohort into these pages.
        // Their sidebar navigation is covered by check_dashboard_shell.cjs.
        const target = new URL(page.url());
        target.searchParams.set('view', view);
        await visit(target.href);
      } else {
        await page.locator(`#runs-view-${view}`).click();
      }
      if (view === "execution") {
        // On narrow screens the sidebar is closed, so its current link is in the
        // page but hidden; the page's own back link shows the view is open.
        await page.waitForSelector("#capacity-nav[aria-current='page']", {state: "attached"});
        await page.waitForSelector("#execution-back-runs");
      } else {
        await page.waitForSelector(view === "usage" ? '#runs-collection[data-view="usage"]' : `#runs-view-${view}[aria-current="page"]`);
      }
    };
    const selectStep = async step => {
      await page.locator(`[data-step="${step}"]`).click();
      await page.waitForFunction(step => document.querySelector('#run-detail')?.dataset.selectedStep === step, step);
    };
    const runTab = async (tab, pane) => {
      const link = page.locator(`#run-tab-${tab}`);
      if (await link.getAttribute("aria-current") !== "page") {
        await link.click();
        await page.waitForSelector(`#run-tab-${tab}[aria-current="page"]`);
      }
      if (tab === "execution" && pane === "graph" && await page.locator("#back-to-graph").isVisible()) {
        await page.locator("#back-to-graph").click();
        await page.waitForSelector('#run-detail[data-pane="graph"]');
      }
      if (tab === "execution" && pane === "inspector" && await page.locator(".loom-graph-pane .loom-mobile-pane").isVisible()) {
        await page.locator(".loom-graph-pane .loom-mobile-pane").click();
        await page.waitForSelector('#run-detail[data-pane="inspector"]');
      }
    };
    page.on("pageerror", (error) => errors.push(error.message));
    await visit(base + "/loom");
    await page.waitForSelector("#runs-table tbody tr");
    await page.waitForFunction(
      () => window.liveSocket && document.querySelector(".phx-connected"),
    );
    // UX-04: local views restore only allowlisted collection configuration.
    await page.locator("#run-view-options summary").click();
    await page.locator('input[name="columns[revision]"]').check();
    await page.waitForSelector('#runs-table th[data-column="revision"]');
    await page.locator("#run-view-name").fill("My review view");
    await page.locator("#save-run-view").click();
    await page.waitForFunction(() => document.querySelector("#run-view-notice").textContent === "View saved.");
    const savedConfig = await page.locator("#runs-collection").getAttribute("data-view-config");
    const savedScope = await page.locator("#runs-collection").getAttribute("data-scope");
    const stored = await page.evaluate(() => Object.entries(localStorage).filter(([key]) => key.startsWith("loom:runs:v1:")));
    assert.equal(stored.length, 1);
    assert.deepEqual(JSON.parse(stored[0][1])[0].params, JSON.parse(savedConfig));
    for (const key of Object.keys(JSON.parse(savedConfig))) assert(["view", "q", "status", "from", "to", "columns"].includes(key));
    await reload();
    await page.locator("#run-view-options summary").click();
    assert.equal(await page.locator("#saved-run-view option").count(), 2);
    await page.locator('input[name="columns[revision]"]').uncheck();
    await page.waitForFunction(() => !document.querySelector('#runs-table th[data-column="revision"]'));
    await page.locator("#saved-run-view").selectOption("0");
    await page.locator("#apply-run-view").click();
    await page.waitForSelector('#runs-table th[data-column="revision"]');
    const portable = new URL(await page.locator("#runs-collection").getAttribute("data-view-url"), base);
    assert.equal(portable.searchParams.get("columns"), JSON.parse(savedConfig).columns);
    await page.locator("#copy-run-view").click();
    await page.waitForFunction(() => /copied|Copy this/.test(document.querySelector("#run-view-notice").textContent));
    await switchWorkspace("sandbox");
    await page.waitForURL(url => url.searchParams.get("workspace") === "sandbox");
    await page.waitForFunction(scope => document.querySelector("#runs-collection").dataset.scope !== scope, savedScope);
    assert.equal(await page.locator("#saved-run-view option").count(), 1);
    assert.equal(await page.locator("#run-view-name").inputValue(), "");
    await switchWorkspace("studio");
    await page.waitForURL(url => url.searchParams.get("workspace") === "studio");
    assert.equal(await page.locator("#saved-run-view option").count(), 2);
    // Corrupted browser storage cannot inject markup or stop the dashboard.
    await page.evaluate(([key]) => localStorage.setItem(key, "not json"), stored[0]);
    await reload();
    await page.locator("#run-view-options summary").click();
    assert.equal(await page.locator("#saved-run-view option").count(), 1);
    assert((await page.locator("#run-view-notice").textContent()).includes("could not be loaded"));
    await page.evaluate(([key]) => localStorage.removeItem(key), stored[0]);
    await visit(base + "/loom");
    // Host-scoped navigation across two resources and a separate instance.
    assert.equal(await page.locator("#workspace-select option").count(), 3);
    await switchWorkspace("review");
    await page.waitForURL(url => url.searchParams.get("workspace") === "review");
    await page.getByRole("link", {name: /^Review queue/}).click();
    await page.waitForSelector("#action-approve");
    const reviewURL = page.url();
    assert.equal(new URL(reviewURL).searchParams.get("workspace"), "review");
    await page.locator("#action-approve").click();
    await page.waitForSelector("#action-confirmation");
    await switchWorkspace("sandbox");
    await page.waitForURL(url => url.pathname === "/loom" && url.searchParams.get("workspace") === "sandbox");
    assert.equal(await page.locator("#action-confirmation").count(), 0);
    assert.equal(await page.locator("#runs-table tbody tr").count(), 1);
    await page.getByRole("link", {name: /^Sandbox draft/}).click();
    await page.waitForSelector("#workflow-graph");
    assert((await page.locator(".loom-run-identity").textContent()).includes("dashboard-sandbox"));
    await selectStep("draft");
    await runTab("output");
    await page.waitForSelector("#attempt-artifacts a");
    assert.equal(new URL(page.url()).searchParams.get("workspace"), "sandbox");
    const sandboxArtifact = await page.locator("#attempt-artifacts a").getAttribute("href");
    assert.equal((await context.request.get(base + sandboxArtifact)).status(), 200);
    assert.equal((await context.request.get(base + sandboxArtifact.replace("workspace=sandbox", "workspace=studio"))).status(), 404);
    await reload();
    await page.waitForSelector("#run-output:not([hidden])");
    assert.equal(await page.getByLabel("Workspace", {exact: true}).inputValue(), "sandbox");
    const sandboxDetailURL = page.url();
    await page.evaluate(() => window.liveSocket.disconnect());
    await page.waitForTimeout(300);
    await page.evaluate(() => window.liveSocket.connect());
    await page.waitForFunction(() => document.querySelector(".phx-connected"));
    await page.waitForTimeout(300);
    assert.equal(new URL(page.url()).pathname, new URL(sandboxDetailURL).pathname, "workspace form recovery navigated away from detail");
    assert.equal(new URL(page.url()).searchParams.get("workspace"), "sandbox");
    assert.equal(new URL(page.url()).searchParams.get("step"), "draft");
    assert.equal(await page.locator("#attempt-evidence").count(), 1);
    await page.setViewportSize({width: 390, height: 844});
    await switchWorkspace("review");
    await page.waitForURL(url => url.pathname === "/loom" && url.searchParams.get("workspace") === "review");
    await page.screenshot({path: output + "-navigation-mobile.png", fullPage: true});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "workspace selector overflows mobile");
    await page.goBack();
    await page.waitForSelector(".phx-connected");
    await page.waitForSelector("#run-output:not([hidden])");
    assert.equal(await page.getByLabel("Workspace", {exact: true}).inputValue(), "sandbox");
    await visit(reviewURL);
    await page.waitForSelector("#action-approve");
    assert.equal(await page.locator("#action-confirmation").count(), 0);
    await visit(base + "/loom?workspace=missing");
    await page.waitForSelector(".loom-error");
    assert.equal(await page.locator("#runs-table").count(), 0);
    await switchWorkspace("studio");
    await page.waitForSelector("#runs-table tbody tr");
    await page.setViewportSize({width: 1440, height: 1080});
    await page.screenshot({path: output + "-navigation.png", fullPage: true});
    // Continue the existing single-workspace bookmark compatibility checks.
    await visit(base + "/loom");
    await page.waitForSelector("#runs-table tbody tr");
    assert((await page.locator("#runs-table tbody tr").count()) >= 6);
    await page.waitForSelector("#runs-table .status-waiting_for_approval");
    await page.setViewportSize({width: 1440, height: 900});
    await page.evaluate(() => window.scrollTo(0, 0));
    const firstRows = await page.locator("#runs-table tbody tr").evaluateAll(rows =>
      rows.slice(0, 5).map(row => ({top: row.getBoundingClientRect().top, bottom: row.getBoundingClientRect().bottom})));
    assert.equal(firstRows.length, 5);
    // The approved layout includes summary cards above the collection.
    assert(firstRows[0].top >= 0 && firstRows[0].bottom <= 900, "first run is below the fold: " + JSON.stringify(firstRows));
    await page.locator("#runs-table tbody tr").nth(4).scrollIntoViewIfNeeded();
    assert(await page.locator("#runs-table tbody tr").nth(4).isVisible());
    await page.evaluate(() => window.scrollTo(0, 0));
    assert.equal(await page.locator("#execution-capacity, #cohort-usage, #finish-history").count(), 0);
    await page.screenshot({ path: output + "-runs.png", fullPage: true });
    await page.setViewportSize({width: 390, height: 844});
    for (const view of ["metrics", "usage", "execution", "all"]) {
      await switchView(view);
      assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), `${view} overflows mobile`);
      await page.screenshot({path: output + `-runs-${view}-mobile.png`, fullPage: true});
    }
    await page.setViewportSize({width: 1440, height: 1080});
    await page.getByLabel("Search runs").fill("Product brief");
    await page.waitForURL(url => url.searchParams.get("q") === "Product brief");
    const cohortFrom = new URL(page.url()).searchParams.get("from");
    const cohortTo = new URL(page.url()).searchParams.get("to");
    assert(cohortFrom && cohortTo, "creation range missing from bookmark");
    await reload();
    assert.equal(await page.locator("#runs-table tbody tr").count(), 1);
    assert.equal(await page.locator("#aggregate-total strong").innerText(), "1");
    assert.equal(Date.parse((await page.getByLabel("Range from (UTC)").inputValue()) + "Z"), Date.parse(cohortFrom + "Z"));
    assert.equal(Date.parse((await page.getByLabel("Range before (UTC)").inputValue()) + "Z"), Date.parse(cohortTo + "Z"));
    // UX-02: preserve the cohort and exact evidence through drill-down and reload.
    const savedCohort = new URL(page.url()).search;
    await page.locator(".loom-run-name").click();
    await page.waitForSelector("#workflow-graph");
    assert.equal(new URL(page.url()).searchParams.get("list_q"), "Product brief");
    await selectStep("draft");
    await page.waitForSelector("#attempt-evidence");
    await page.locator(".loom-attempt-link").last().click();
    await page.waitForURL(url => !!url.searchParams.get("attempt"));
    const savedAttempt = new URL(page.url()).searchParams.get("attempt");
    // Restore the original horizontal graph above inspector and right-hand history.
    await page.setViewportSize({width: 1440, height: 900});
    const graphBox = await page.locator(".loom-graph-pane").boundingBox();
    const inspectorBox = await page.locator("#step-inspector").boundingBox();
    const historyBox = await page.locator("#run-history").boundingBox();
    assert(graphBox.width > 1000, "graph lost its full desktop width");
    assert(inspectorBox.y >= graphBox.y + graphBox.height);
    assert(historyBox.x >= inspectorBox.x + inspectorBox.width);
    assert(Math.abs(historyBox.y - inspectorBox.y) < 2);
    assert.equal(await page.locator("[data-zoom-label]").innerText(), "100%");
    assert.equal(await page.locator("#step-inspector").evaluate(el => getComputedStyle(el).overflowY), "visible");
    assert.equal(await page.locator("#run-tab-history").count(), 0);
    await page.getByRole("button", {name: "Zoom in", exact: true}).click();
    const retainedTransform = await page.locator("[data-viewport]").evaluate(el => el.style.transform);
    await runTab("logs");
    await runTab("execution");
    await page.waitForTimeout(1100);
    assert.equal(await page.locator("[data-viewport]").evaluate(el => el.style.transform), retainedTransform);
    await page.screenshot({path: output + "-execution-history-right.png"});
    await page.setViewportSize({width: 390, height: 844});
    assert(await page.locator("#step-inspector").isVisible());
    assert(!(await page.locator("#workflow-graph").isVisible()));
    await page.locator("#back-to-graph").focus();
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => document.activeElement.matches('.loom-node[data-step="draft"]'));
    assert(!(await page.locator("#step-inspector").isVisible()));
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => document.activeElement.id === "step-inspector-title");
    for (const tab of ["logs", "output", "decisions", "usage", "execution"]) {
      await runTab(tab);
      assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), `${tab} overflows mobile`);
      assert(await page.locator(`#run-${tab}`).isVisible());
    }
    await page.screenshot({path: output + "-execution-mobile.png", fullPage: true});
    await page.setViewportSize({width: 1440, height: 1080});
    const legacyArtifact = new URL(page.url());
    legacyArtifact.searchParams.delete("tab");
    legacyArtifact.hash = "attempt-artifacts";
    await visit(legacyArtifact.toString());
    await page.waitForSelector("#run-tab-output[aria-current=page]");
    await page.waitForSelector("#attempt-artifacts a");
    assert.equal(new URL(page.url()).searchParams.get("attempt"), savedAttempt);

    await runTab("logs");
    await page.getByLabel("Search captured logs").fill("draft");
    await page.waitForURL(url => url.searchParams.get("log_q") === "draft");
    await reload();
    assert.equal(new URL(page.url()).searchParams.get("attempt"), savedAttempt);
    assert.equal(await page.getByLabel("Search captured logs").inputValue(), "draft");
    assert((await page.locator(".loom-run-meta").innerText()).includes("Created"));
    assert((await page.locator(".loom-run-meta").innerText()).includes("Total elapsed"));
    await page.screenshot({path: output + "-run-context.png", fullPage: true});
    await page.locator(".loom-back").click();
    await page.waitForSelector("#runs-table tbody tr");
    assert.equal(new URL(page.url()).search, savedCohort);
    assert.equal(await page.locator("#runs-table tbody tr").count(), 1);
    await page.goBack();
    await page.waitForSelector(".phx-connected #run-logs:not([hidden])");
    assert.equal(new URL(page.url()).searchParams.get("attempt"), savedAttempt);
    await page.locator(".loom-back").click();
    await page.waitForSelector("#runs-table tbody tr");
    await switchView("execution");
    await page.locator('#capacity-cohort-details > summary').click();
    assert.equal(await page.locator("#executor-gates strong").innerText(), "1");
    assert.equal(await page.locator("#reservations-held strong").innerText(), "0");
    assert.equal(await page.locator("#reservations-released strong").innerText(), "2");
    assert.equal(await page.locator("#reservations-limit strong").innerText(), "Unlimited");
    await switchView("usage");
    await page.locator("#usage-notes > summary").click();
    const usageObservedAt = await page.locator("#usage-freshness time").getAttribute("datetime");
    await page.waitForFunction(observedAt =>
      document.querySelector("#usage-freshness time")?.getAttribute("datetime") !== observedAt,
      usageObservedAt);
    assert(await page.locator("#usage-notes").evaluate(el => el.open),
      "accounting notes collapsed on live refresh");
    assert((await page.locator("#usage-coverage").innerText()).includes("2 stored attempts"));
    if (process.env.LOOM_CHECK_BUDGET === "1") {
      assert.equal(await page.locator("#usage-verified strong").innerText(), "0");
      assert.equal(await page.locator("#usage-total strong").innerText(), "0");
      assert((await page.locator("#usage-total").innerText()).includes("Complete accounting coverage"));
    } else {
      assert.equal(await page.locator("#usage-total strong").innerText(), "—");
    }
    assert((await page.locator("#usage-freshness").innerText()).includes("superseded attempts"));
    await switchView("execution");
    await page.locator('#capacity-cohort-details > summary').click();
    assert((await page.locator("#executor-boundaries").innerText()).includes("do not show available slots"));
    assert.equal(await page.locator("#executor-operations tbody tr").count(), 2);
    await page.locator("#execution-nav").click();
    await page.waitForSelector("#executor-inventory-table");
    assert.equal(await page.locator("#executor-inventory-table tbody tr").count(), 4);
    assert.equal(await page.locator('[data-executor="demo-healthy"] .health-healthy').innerText(), "Healthy");
    assert.equal(await page.locator('[data-executor="demo-stale"] .health-unknown').innerText(), "Unknown");
    assert.equal(await page.locator('[data-executor="demo-stale"] td').nth(6).innerText(), "—");
    assert((await page.locator("#executor-inventory-boundary").innerText()).includes("time range do not filter this inventory"));
    await page.locator("#capacity-nav").click();
    await page.waitForSelector("#api-telemetry-details");
    const telemetry = page.locator("#api-telemetry-details");
    await telemetry.locator("summary").focus();
    await page.keyboard.press("Enter");
    assert.equal(await page.locator("#api-telemetry-table tbody tr").count(), 20);
    assert((await page.locator("#telemetry-freshness").innerText()).includes("do not apply"));
    const metrics = await context.request.get(base + "/demo/metrics", {headers: {accept: "text/plain"}});
    assert.equal(metrics.status(), 200);
    assert(metrics.headers()["content-type"].includes("version=0.0.4"));
    assert((await metrics.text()).includes("# TYPE loom_api_duration_seconds histogram"));
    await page.waitForTimeout(1200);
    assert(await telemetry.evaluate(el => el.open), "telemetry collapsed on refresh");
    await switchView("metrics");
    assert.equal(await page.locator("#history-total strong").innerText(), "0");
    assert.equal(await page.locator("#history-duration strong").innerText(), "—");
    assert.equal(await page.locator("#finish-buckets tbody tr").count(), 24);
    const buckets = page.locator("#finish-bucket-details");
    await buckets.locator("summary").focus();
    await page.keyboard.press("Enter");
    await page.evaluate(() => {
      window.historyPatches = 0;
      document.addEventListener("phx:update", () => window.historyPatches++);
    });
    await page.waitForFunction(() => window.historyPatches >= 2);
    assert(await buckets.evaluate(el => el.open), "finish buckets collapsed on refresh");

    await page.setViewportSize({ width: 390, height: 844 });
    await page.screenshot({ path: output + "-cohort-mobile.png", fullPage: true });
    const overflow = await page.evaluate(() => [...document.querySelectorAll(".loom-dashboard *")]
      .filter(el => el.getBoundingClientRect().right > innerWidth + 1 && !el.closest(".loom-table-scroll"))
      .map(el => ({tag: el.tagName, id: el.id, class: el.className, right: el.getBoundingClientRect().right})));
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth + 1), "cohort filters overflow mobile: " + JSON.stringify(overflow));
    await buckets.locator("summary").click();
    await page.setViewportSize({ width: 1440, height: 1080 });
    await switchView("all");
    await page.getByRole("link", { name: /^Product brief/ }).click();
    await page.waitForSelector(
      '#workflow-graph [data-step="accept"][aria-current="step"]',
    );
    await selectStep("draft");
    await page.waitForURL(url => url.searchParams.get("step") === "draft");
    await page.waitForSelector("#attempt-evidence > pre");
    assert(
      (await page.locator("#attempt-evidence").innerText()).includes("draft-v1"),
    );
    await page.locator(".loom-attempt-link").focus();
    await page.keyboard.press("Enter");
    await page.waitForURL(url => !!url.searchParams.get("attempt") && url.searchParams.get("step") === "draft");
    await runTab("output");
    await page.waitForSelector("#attempt-inspection details");
    assert((await page.locator("#attempt-inspection").textContent()).includes("Unknown"));
    const productText = page.locator('#attempt-inspection details').filter({has: page.locator('summary', {hasText: 'Draft text'})});
    assert(await productText.evaluate(el => el.open), "primary result should open automatically");
    assert(await page.locator(".loom-recorded-output").evaluate(el => !el.open), "raw output should be secondary");
    assert((await page.locator("#output-verification").innerText()).includes("1 unknown"));
    await productText.locator("summary").focus();
    await page.keyboard.press("Enter");
    await page.waitForTimeout(1100);
    assert(await productText.evaluate(el => !el.open), "closed result reopened on refresh");
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => [...document.querySelectorAll('#attempt-inspection details')].some(d => d.open && d.querySelector('summary').textContent === 'Draft text'));
    await page.waitForTimeout(1200);
    assert(await productText.getAttribute("open") !== null, "product evidence collapsed on refresh");
    assert((await productText.textContent()).includes("A clear first draft"));
    const evaluationDetails = page.locator('#attempt-inspection .loom-evaluation-provenance[id$="-draft-checks"]');
    await evaluationDetails.locator("summary").focus();
    await page.keyboard.press("Enter");
    assert((await evaluationDetails.innerText()).includes("Demo content check"));
    assert((await evaluationDetails.innerText()).includes("Evaluation environment"));
    assert((await evaluationDetails.innerText()).includes("Erlang/OTP"));
    assert((await evaluationDetails.innerText()).includes("Loom Elixir SDK"));
    assert((await evaluationDetails.innerText()).includes("Synthetic image · no container"));
    assert((await evaluationDetails.innerText()).includes("Declared"));
    assert((await evaluationDetails.innerText()).includes("Observed"));
    assert((await evaluationDetails.innerText()).includes(new URL(page.url()).searchParams.get("attempt")));
    await page.waitForTimeout(1100);
    assert(await evaluationDetails.getAttribute("open") !== null, "evaluation details collapsed on refresh");
    await page.locator("#attempt-inspection").screenshot({path: output + "-product-evidence.png"});
    await page.setViewportSize({width: 390, height: 844});
    await page.locator("#attempt-inspection").screenshot({path: output + "-product-evidence-mobile.png"});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "product evidence overflows mobile");
    await page.setViewportSize({width: 1440, height: 1080});
    const comparison = page.locator(".loom-evaluation-comparison");
    await comparison.locator("summary").focus();
    await page.keyboard.press("Enter");
    const reviewBaseline = await page.locator("#evaluation-baseline option").evaluateAll(options => options.find(o => o.textContent.trim().startsWith("review ·")).value);
    await page.locator("#evaluation-baseline").selectOption(reviewBaseline);
    await page.waitForFunction(() => new URL(location.href).searchParams.has("compare_attempt"));
    await page.waitForSelector("#evaluation-comparison-results");
    assert((await comparison.innerText()).includes("Same recorded evaluation"));
    assert((await comparison.innerText()).includes("Recorded environment matches · partial inventory"));
    const comparisonIdentities = comparison.locator(".loom-evaluation-provenance").first();
    await comparisonIdentities.locator("summary").click();
    assert((await comparisonIdentities.innerText()).includes("Evaluation environment"));
    assert((await comparisonIdentities.innerText()).includes("Loom Elixir SDK"));
    assert((await comparisonIdentities.innerText()).includes("Synthetic image · no container"));
    assert((await comparisonIdentities.innerText()).includes("Declared"));
    assert((await comparison.innerText()).includes("Panel absent from selected attempt"));
    await page.waitForTimeout(1200);
    assert(await comparison.evaluate(el => el.open), "comparison collapsed on refresh");
    assert.equal(await page.locator("#evaluation-baseline").inputValue(), reviewBaseline);
    await comparison.screenshot({path: output + "-evaluation-comparison.png"});
    await page.setViewportSize({width: 390, height: 844});
    await comparison.screenshot({path: output + "-evaluation-comparison-mobile.png"});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "comparison overflows mobile");
    await reload();
    await page.waitForSelector("#evaluation-comparison-results");
    assert(await comparison.evaluate(el => el.open), "bookmarked comparison did not open");
    assert.equal(await page.locator("#evaluation-baseline").inputValue(), reviewBaseline);
    await page.locator("#evaluation-baseline").selectOption("");
    await page.waitForFunction(() => !new URL(location.href).searchParams.has("compare_attempt"));
    assert.equal(await page.locator("#evaluation-comparison-results").count(), 0);
    await comparison.locator("summary").click();
    await page.setViewportSize({width: 1440, height: 1080});
    const artifact = page.locator("#attempt-artifacts a");
    assert.equal(await artifact.locator("span").first().innerText(), "Execution report · JSON");
    const artifactDetails = page.locator("#attempt-artifacts .loom-artifact-metadata");
    await artifactDetails.locator("summary").focus();
    await page.keyboard.press("Enter");
    await page.waitForTimeout(1100);
    assert(await artifactDetails.evaluate(el => el.open), "artifact details collapsed on refresh");
    const fileDetails = await artifactDetails.innerText();
    await page.setViewportSize({width: 390, height: 844});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "artifact metadata overflows mobile");
    await page.locator("#attempt-artifacts").screenshot({path: output + "-artifact-mobile.png"});
    await page.setViewportSize({width: 1440, height: 1080});
    await artifact.focus();
    const downloadPromise = page.waitForEvent("download");
    await page.keyboard.press("Enter");
    const download = await downloadPromise;
    assert.equal(download.suggestedFilename(), "execution-report.json");
    const reportBytes = fs.readFileSync(await download.path());
    assert(fileDetails.includes(`${reportBytes.length} bytes`));
    assert(fileDetails.includes(crypto.createHash("sha256").update(reportBytes).digest("hex")));
    const report = JSON.parse(reportBytes.toString("utf8"));
    assert.equal(report.attempt_id, new URL(page.url()).searchParams.get("attempt"));
    assert.equal(report.step_id, "draft");
    assert.equal(report.output.version, "draft-v1");
    assert.equal(report.workflow_id, new URL(page.url()).pathname.split("/").pop());
    assert.equal(report.input, undefined);
    await runTab("execution", "inspector");
    await page.locator(".loom-evidence-input summary").click();
    assert((await page.locator(".loom-evidence-input").innerText()).includes("Product brief"));
    // Native details state belongs to the browser. Timer patches must preserve it
    // while still refreshing the contents and enforcing read revocation.
    await page.evaluate(() => {
      window.disclosurePatches = 0;
      document.addEventListener("phx:update", () => window.disclosurePatches++);
    });
    const identity = page.locator(".loom-run-identity");
    const input = page.locator(".loom-evidence-input");
    await identity.locator("summary").focus();
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => window.disclosurePatches >= 2);
    assert(await identity.evaluate(el => el.open), "run identity collapsed on refresh");
    assert(await input.evaluate(el => el.open), "attempt input collapsed on refresh");
    await identity.locator("summary").click();
    await input.locator("summary").click();
    await page.evaluate(() => { window.disclosurePatches = 0; });
    await page.waitForFunction(() => window.disclosurePatches >= 2);
    assert(!(await identity.evaluate(el => el.open)), "closed run identity reopened on refresh");
    assert(!(await input.evaluate(el => el.open)), "closed attempt input reopened on refresh");
    await runTab("logs");
    await page.getByLabel("Search captured logs").fill("fixture");
    await page.waitForURL(url => url.searchParams.get("log_q") === "fixture" && url.searchParams.get("step") === "draft");
    const evidenceURL = page.url();
    await reload();
    assert.equal(await page.getByLabel("Search captured logs").inputValue(), "fixture");
    assert((await page.locator("#captured-logs").innerText()).includes("No captured logs"));
    await page.screenshot({ path: output + "-evidence.png", fullPage: true });
    await page.setViewportSize({ width: 390, height: 844 });
    await runTab("execution", "inspector");
    await page.locator(".loom-evidence-input summary").click();
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth + 1), "attempt evidence overflows mobile");
    await page.screenshot({ path: output + "-evidence-mobile.png", fullPage: true });
    await page.setViewportSize({ width: 1440, height: 1080 });
    assert.equal(new URL(page.url()).searchParams.get("attempt"), new URL(evidenceURL).searchParams.get("attempt"));
    await runTab("execution", "graph");
    const initial = await page
      .locator("[data-viewport]")
      .evaluate((el) => el.style.transform);
    await page.getByRole("button", { name: "Zoom in", exact: true }).click();
    assert.notEqual(
      await page
        .locator("[data-viewport]")
        .evaluate((el) => el.style.transform),
      initial,
    );
    await page.getByRole("button", { name: "Fit graph" }).click();
    const graph = await page.locator("#workflow-graph").boundingBox();
    const beforePan = await page
      .locator("[data-viewport]")
      .evaluate((el) => el.style.transform);
    await page.mouse.move(graph.x + 80, graph.y + graph.height - 60);
    await page.mouse.down();
    await page.mouse.move(graph.x + 150, graph.y + graph.height - 80);
    await page.mouse.up();
    assert.notEqual(
      await page
        .locator("[data-viewport]")
        .evaluate((el) => el.style.transform),
      beforePan,
    );
    await page.getByRole("button", { name: "Fit graph" }).click();
    await selectStep("accept");
    await page.waitForURL(url => url.searchParams.get("step") === "accept");
    await page.screenshot({ path: output + "-detail.png", fullPage: true });
    const awaitingURL = page.url();
    // The host owns this demo action. The dashboard only observes the new run.
    await startSampleRun();
    await page.waitForSelector(".phx-connected");
    await page.waitForSelector("#workflow-graph");
    await page.waitForFunction(
      () => window.liveSocket && document.querySelector(".phx-connected"),
    );
    const runURL = page.url();
    await selectStep("draft");
    await runTab("logs");
    await page.waitForSelector("#activity-1");
    assert((await page.locator("#activity-1").innerText()).includes("[REDACTED]"));
    await page.locator("#toggle-activity").click();
    await page.waitForFunction(() => document.querySelector("#live-activity")?.dataset.follow === "false");
    const frozen = await page.locator(".loom-activity-entries").innerText();
    const frozenModel = await page.locator("#model-activity").textContent();
    await page.waitForTimeout(700);
    assert.equal(await page.locator(".loom-activity-entries").innerText(), frozen);
    assert.equal(await page.locator("#model-activity").textContent(), frozenModel);
    assert.equal(await page.locator("#live-activity").getAttribute("data-follow"), "false");
    await page.waitForSelector("#activity-unread");
    assert.equal(await page.locator(".loom-activity-entries").innerText(), frozen);
    await page.locator("#toggle-activity").click();
    // Reconnect from the acknowledged follow URL, not an in-flight resume patch.
    await page.waitForURL(url => url.searchParams.get("activity_paused") !== "1");
    await page.waitForFunction(() => document.querySelector("#live-activity")?.dataset.follow === "true");
    await page.evaluate(() => window.liveSocket.disconnect());
    await page.waitForTimeout(1200);
    await page.evaluate(() => window.liveSocket.connect());
    // All entries can be there already; a click before the page has rejoined reloads it.
    await page.waitForSelector(".phx-connected #live-activity");
    await page.waitForSelector("#activity-12");
    await page.waitForSelector("#activity-19");
    assert.equal(await page.locator(".loom-activity-entry").count(), 19); // progress + span observations
    assert.equal(await page.locator("#activity-unread").count(), 0);
    await runTab("usage");
    const modelActivity = await page.locator("#model-activity").textContent();
    assert(modelActivity.includes("Synthetic counts · no LLM"));
    assert(modelActivity.includes("Tool · Failed"));
    assert(modelActivity.includes("Reported models"));
    assert(modelActivity.includes("Synthetic drafter · no LLM"));
    assert(modelActivity.includes("Synthetic helper · no LLM"));
    assert((await page.locator("#token-usage-reports").innerText()).includes("Synthetic helper · no LLM"));
    assert((await page.locator("#token-usage-reports").innerText()).includes("123"));
    assert.equal(await page.locator("#token-usage-reports tbody tr").count(), 1);
    await page.waitForSelector('[data-report-revision="2"]', {state: "attached"});
    assert((await page.locator("#attempt-token-report").innerText()).includes("125"));
    assert((await page.locator("#attempt-host-report").innerText()).includes("Sample deployer"));
    await page.locator("#attempt-host-report summary").focus();
    await page.keyboard.press("Enter");
    assert((await page.locator('[data-report-revision="2"]').innerText()).includes("two delayed input tokens"));
    await page.waitForTimeout(1100);
    assert(await page.locator("#attempt-host-report details").getAttribute("open") !== null);
    await page.locator("#workflow-token-usage summary").focus();
    await page.keyboard.press("Enter");
    assert((await page.locator('#workflow-token-usage [data-metric="input_tokens"]').innerText()).includes("125"));
    assert((await page.locator('#workflow-token-usage [data-metric="cache_creation_input_tokens"]').innerText()).includes("7"));
    assert((await page.locator('#workflow-token-usage [data-metric="reasoning_output_tokens"]').innerText()).includes("Unknown"));
    await page.waitForTimeout(1100);
    assert(await page.locator("#workflow-token-usage details").getAttribute("open") !== null);
    await page.waitForSelector("#run-updates:not([hidden])");
    const updatedAttempt = new URL(page.url()).searchParams.get("attempt");
    await page.locator("#run-updates").click();
    await page.waitForSelector("#run-execution:not([hidden]) #run-history #event-history");
    assert.equal(new URL(page.url()).searchParams.get("attempt"), updatedAttempt);
    assert(!(await page.locator("#run-updates").isVisible()));
    const sequences = await page.locator(".loom-activity-entry").evaluateAll(rows => rows.map(row => Number(row.dataset.sequence)));
    assert.deepEqual(sequences, Array.from({length: 19}, (_, i) => i + 1));
    assert(!(await page.locator("#live-activity").innerText()).includes("fixture-secret"));
    await runTab("logs");
    await page.getByLabel("Activity level").selectOption("warning");
    await page.waitForFunction(() => document.querySelectorAll(".loom-activity-entry").length === 1);
    assert((await page.locator(".loom-activity-entry").innerText()).includes("progress 06"));
    assert.equal(await page.locator("#model-activity").textContent(), modelActivity);
    await page.getByLabel("Activity level").selectOption("");
    await page.waitForSelector("#activity-12");
    await page.screenshot({path: output + "-activity.png", fullPage: true});
    await page.setViewportSize({width: 390, height: 844});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth + 1), "activity overflows mobile");
    await runTab("usage");
    const tokenScroll = page.getByRole("region", {name: "Workflow token totals"});
    assert(await tokenScroll.evaluate(el => el.scrollWidth > el.clientWidth), "mobile token table should scroll within its panel");
    await tokenScroll.focus();
    await page.keyboard.press("ArrowRight");
    await page.waitForFunction(() => document.querySelector('[aria-label="Workflow token totals"]').scrollLeft > 0);
    await page.screenshot({path: output + "-activity-mobile.png", fullPage: true});
    await page.setViewportSize({width: 1440, height: 1080});
    await visit(runURL);
    await page.waitForFunction(() => window.liveSocket && document.querySelector(".phx-connected"));
    await page.evaluate(() => window.liveSocket.disconnect());
    await page.waitForTimeout(11_000);
    await page.evaluate(() => window.liveSocket.connect());
    await page.waitForSelector(
      '.phx-connected #workflow-graph [data-step="accept"][aria-current="step"]',
    );
    assert.equal(page.url(), runURL);
    assert(
      (await page.locator("#step-inspector").innerText()).includes(
        "Approval gate",
      ),
    );
    // A completely new view catches up from the engine too.
    await visit(base + "/loom");
    await visit(runURL);
    await page.waitForSelector('#workflow-graph [data-step="accept"]');
    await runTab("decisions");
    assert((await page.locator("#decision-target").innerText()).includes("Rejects this workflow"));
    assert((await page.locator("#decision-target").innerText()).includes("Directly downstream"));
    const boundEvidence = page.locator(".loom-decision-evidence");
    assert(await boundEvidence.evaluate(el => !el.open));
    await boundEvidence.locator("summary").focus();
    await page.keyboard.press("Enter");
    await page.waitForTimeout(1100);
    assert(await boundEvidence.evaluate(el => el.open), "decision evidence collapsed on refresh");
    await boundEvidence.locator("summary").click();
    await page.locator("#approval-review").screenshot({path: output + "-decision-target.png"});
    await page.setViewportSize({width: 390, height: 844});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "decision target overflows mobile");
    await page.locator("#approval-review").screenshot({path: output + "-decision-target-mobile.png"});
    await page.setViewportSize({width: 1440, height: 1080});
    await page.locator("#candidate-evidence-links a").focus();
    await page.keyboard.press("Enter");
    await page.waitForSelector('#attempt-inspection details[id$="-review-outcome"]');
    const reviewDetails = page.locator('#attempt-inspection .loom-evaluation-provenance[id$="-review-outcome"]');
    await reviewDetails.locator("summary").click();
    assert((await reviewDetails.innerText()).includes("Demo reviewer"));
    assert((await page.locator("#attempt-inspection").textContent()).includes("not an independent editorial evaluation"));
    await visit(runURL);
    await page.waitForSelector("#action-approve");
    await page.setViewportSize({ width: 390, height: 844 });
    await page.waitForFunction(
      () =>
        parseInt(document.querySelector("[data-zoom-label]").textContent, 10) <=
        100,
    );
    await page.screenshot({ path: output + "-mobile.png", fullPage: true });
    assert(
      await page.evaluate(
        () => document.documentElement.scrollWidth <= window.innerWidth + 1,
      ),
      "mobile layout overflows",
    );
    // Real operator actions go through the dashboard's host-authorized SDK path.
    await page.locator("#action-approve").click();
    await page.waitForSelector("#action-confirmation");
    await page.waitForFunction(() => document.activeElement.id === "action-confirmation-title");
    await page.screenshot({ path: output + "-confirmation.png", fullPage: true });
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth + 1), "confirmation overflows mobile");
    await page.getByRole("button", { name: "Confirm approval", exact: true }).click();
    await page.waitForSelector(".loom-heading .status-completed");
    assert((await page.locator("#action-notice").innerText()).includes("Approval accepted"));
    await runTab("decisions");
    await page.locator("#approval-history > details > summary").focus();
    await page.keyboard.press("Enter");
    await page.locator(".loom-approval-list a").focus();
    await page.keyboard.press("Enter");
    await page.waitForSelector("#approval-record");
    assert((await page.locator("#approval-record").textContent()).includes("Approved"));
    const approvalURL = page.url();
    await page.waitForTimeout(1200);
    assert(await page.locator("#approval-history > details").getAttribute("open") !== null);
    await page.locator("#approval-history").screenshot({path: output + "-approval-mobile.png"});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "approval history overflows mobile");
    await reload();
    await page.waitForSelector(".phx-connected #approval-record");
    await page.evaluate(() => window.liveSocket.disconnect());
    await page.evaluate(() => window.liveSocket.connect());
    await page.waitForSelector(".phx-connected #approval-record");
    assert.equal(page.url(), approvalURL);
    assert.equal(await page.locator(".loom-approval-list li").count(), 1);
    assert.equal(await page.locator("#action-confirmation").count(), 0);
    await page.setViewportSize({ width: 1440, height: 1080 });
    await page.locator("#approval-history").screenshot({path: output + "-approval.png"});
    await page.getByRole("link", {name: "View current gate", exact: true}).click();
    await page.waitForSelector('#workflow-graph [data-step="accept"][aria-current="step"]', {state: 'attached'});
    await page.getByRole("link", {name: "View event context", exact: true}).click();
    await page.getByRole("link", {name: "View approval record", exact: true}).click();
    await page.waitForSelector("#approval-record");
    await visit(awaitingURL);
    await page.locator("#action-reject").click();
    await page.getByRole("button", { name: "Confirm rejection", exact: true }).click();
    await page.waitForSelector(".loom-heading .status-rejected");
    await runTab("decisions");
    await page.locator("#approval-history > details > summary").click();
    assert((await page.locator(".loom-approval-list").innerText()).includes("Rejected"));
    await startSampleRun();
    await page.waitForSelector(".phx-connected");
    // The sample advances several revisions while streaming. Review cancellation
    // at its stable approval gate so the fixture does not submit a stale preview.
    await page.waitForSelector(".phx-connected .loom-heading .status-waiting_for_approval");
    await page.locator("#action-cancel").click();
    await page.getByLabel("Cancellation reason").fill("Browser operator fixture");
    await page.getByRole("button", { name: "Confirm cancellation", exact: true }).click();
    await page.waitForSelector(".loom-heading .status-cancelled");
    assert((await page.locator("#action-notice").innerText()).includes("Cancellation requested"));
    await visit(base + "/loom?q=Recovered+draft");
    await page.getByRole("link", {name: /^Recovered draft/}).click();
    await page.waitForSelector("#action-reconcile");
    await page.locator("#action-reconcile").focus();
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => document.activeElement.id === "action-confirmation-title");
    assert((await page.locator("#action-confirmation").innerText()).includes("without restarting work"));
    await page.getByRole("button", {name: "Confirm outcome check", exact: true}).click();
    await page.waitForFunction(() => document.querySelector("#attempt-reconciliation")?.textContent.includes("observation has been recorded"));
    assert((await page.locator("#attempt-reconciliation").innerText()).includes("Completed"));
    await page.waitForSelector(".loom-heading .status-suspended");
    assert.equal(await page.locator("#action-reconcile").count(), 0);
    const recoveryURL = page.url();
    await reload();
    await runTab("execution", "inspector");
    await page.waitForSelector("#attempt-reconciliation");
    assert.equal(page.url(), recoveryURL);
    assert((await page.locator("#attempt-evidence").innerText()).includes("Recovered draft"));
    await page.screenshot({path: output + "-reconciliation.png", fullPage: true});
    await page.setViewportSize({width: 390, height: 844});
    await runTab("execution", "inspector");
    await page.screenshot({path: output + "-reconciliation-mobile.png", fullPage: true});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth + 1), "reconciliation overflows mobile");
    await page.setViewportSize({width: 1440, height: 1080});
    await page.locator("#action-resume").focus();
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => document.activeElement.id === "action-confirmation-title");
    assert((await page.locator("#action-confirmation").innerText()).includes("original deadline"));
    await page.setViewportSize({width: 390, height: 844});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth + 1), "continuation confirmation overflows mobile");
    await page.screenshot({path: output + "-resume-confirmation-mobile.png", fullPage: true});
    await page.getByRole("button", {name: "Confirm continuation", exact: true}).click();
    await page.waitForSelector(".loom-heading .status-waiting_for_approval");
    assert.equal(await page.locator("#action-resume").count(), 0);
    const resumedDraftURL = new URL(page.url());
    resumedDraftURL.searchParams.set("step", "draft");
    await visit(resumedDraftURL.toString());
    await reload();
    await page.waitForSelector("#attempt-evidence");
    assert((await page.locator("#attempt-evidence").innerText()).includes("Recovered draft"));
    assert.equal(await page.locator(".loom-attempt-list li").count(), 1);
    await page.screenshot({path: output + "-resumed-mobile.png", fullPage: true});
    await page.setViewportSize({width: 1440, height: 1080});
    await visit(base + "/loom?q=Repair+guard");
    await page.getByRole("link", {name: /^Repair guard · Repeated candidate/}).click();
    await selectStep("repair-2");
    await page.waitForURL(url => url.searchParams.get("step") === "repair-2" && url.searchParams.get("pane") === "inspector");
    await page.waitForSelector("#repair-policy");
    assert((await page.locator("#repair-policy").innerText()).includes("candidate was already considered"));
    assert.equal(await page.locator(".loom-attempt-list li").count(), 0);
    assert.equal(await page.locator("#action-retry").count(), 0);
    await page.setViewportSize({width: 390, height: 844});
    await page.locator("#repair-policy summary").focus();
    await page.keyboard.press("Enter");
    assert(await page.locator("#repair-policy details").evaluate(el => el.open), "keyboard did not open repair disclosure");
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth + 1), "repair policy overflows mobile");
    await page.waitForTimeout(1200);
    assert(await page.locator("#repair-policy details").evaluate(el => el.open), "repair disclosure collapsed on refresh");
    await page.screenshot({path: output + "-repair-blocked-mobile.png", fullPage: true});
    await reload();
    await page.waitForSelector("#repair-policy");
    assert((await page.locator("#repair-policy").innerText()).includes("candidate was already considered"));
    await page.locator("#repair-policy a").focus();
    await page.keyboard.press("Enter");
    await page.waitForURL(url => url.searchParams.get("step") === "assess-2");
    await visit(base + "/loom?q=Repair+guard");
    await page.getByRole("link", {name: /^Repair guard · Already satisfied/}).click();
    await selectStep("repair-2");
    await page.waitForURL(url => url.searchParams.get("step") === "repair-2" && url.searchParams.get("pane") === "inspector");
    await page.waitForSelector("#repair-policy");
    assert((await page.locator("#execution-evidence").innerText()).includes("No executor call was needed"));
    await page.screenshot({path: output + "-repair-satisfied-mobile.png", fullPage: true});
    await page.setViewportSize({width: 1440, height: 1080});
    await visit(base + "/loom?q=Retryable+draft");
    await page.getByRole("link", {name: /^Retryable draft/}).click();
    await page.waitForSelector("#action-reconcile");
    assert.equal(await page.locator("#action-retry").count(), 0);
    await page.locator("#action-reconcile").click();
    await page.getByRole("button", {name: "Confirm outcome check", exact: true}).click();
    await page.waitForSelector("#action-retry");
    await page.locator("#action-schedule_retry").focus();
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => document.activeElement.id === "action-confirmation-title");
    assert((await page.locator("#action-confirmation").innerText()).includes("Not before"));
    await page.setViewportSize({width: 390, height: 844});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth + 1), "schedule confirmation overflows mobile");
    await page.screenshot({path: output + "-schedule-confirmation-mobile.png", fullPage: true});
    await page.getByRole("button", {name: "Confirm retry schedule", exact: true}).click();
    await page.waitForSelector("#action-cancel_retry");
    assert.equal(await page.locator("#action-retry").count(), 0);
    await runTab("execution", "inspector");
    assert((await page.locator("#retry-schedule").innerText()).includes("Waiting until"));
    await reload();
    await page.waitForSelector("#action-cancel_retry");
    await page.screenshot({path: output + "-scheduled-mobile.png", fullPage: true});
    await page.locator("#action-cancel_retry").focus();
    await page.keyboard.press("Enter");
    await page.getByRole("button", {name: "Confirm schedule cancellation", exact: true}).click();
    await page.waitForSelector("#action-retry");
    assert((await page.locator("#retry-schedule").innerText()).includes("Cancelled before activation"));
    await page.locator("#action-retry").focus();
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => document.activeElement.id === "action-confirmation-title");
    assert((await page.locator("#action-confirmation").innerText()).includes("own budget reservation"));
    await page.setViewportSize({width: 390, height: 844});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth + 1), "retry confirmation overflows mobile");
    await page.screenshot({path: output + "-retry-confirmation-mobile.png", fullPage: true});
    await page.getByRole("button", {name: "Confirm retry", exact: true}).click();
    await page.waitForSelector(".loom-heading .status-waiting_for_approval");
    // A retry must not silently replace the inspected attempt. Select the new
    // attempt explicitly, then verify its result survives reload.
    const supersededAttempt = new URL(page.url()).searchParams.get("attempt");
    assert((await page.locator("#attempt-retry").innerText()).includes("superseded"));
    assert.equal(await page.locator(".loom-attempt-list li").count(), 2);
    await page.locator(".loom-attempt-list li").last().getByRole("link").click();
    await page.waitForURL(url => url.searchParams.get("attempt") !== supersededAttempt);
    await page.waitForFunction(() => document.querySelector("#attempt-evidence")?.textContent.includes("Retried draft"));
    await reload();
    await page.waitForSelector("#attempt-retry");
    await page.screenshot({path: output + "-retried-mobile.png", fullPage: true});
    await page.locator(".loom-attempt-list li").first().getByRole("link").click();
    await page.waitForFunction(() => document.querySelector("#attempt-retry")?.textContent.includes("superseded"));
    assert.equal(await page.locator("#action-retry").count(), 0);
    await page.setViewportSize({width: 1440, height: 1080});
    await visit(base + "/loom?q=External+draft");
    await page.getByRole("link", {name: /^External draft/}).click();
    await page.waitForSelector("#action-cancel_effect");
    await page.locator("#action-cancel_effect").focus();
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => document.activeElement.id === "action-confirmation-title");
    assert((await page.locator("#action-confirmation").innerText()).includes("It may already have completed"));
    await page.setViewportSize({width: 390, height: 844});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth + 1), "external cancellation confirmation overflows mobile");
    await page.getByRole("button", {name: "Confirm external cancellation", exact: true}).click();
    await page.waitForFunction(() => document.querySelector("#attempt-reconciliation")?.textContent.includes("Cancelled"));
    await page.waitForSelector(".loom-heading .status-suspended");
    assert((await page.locator("#attempt-reconciliation").innerText()).includes("External cancellation requested"));
    assert.equal(await page.locator("#action-cancel_effect").count(), 0);
    await runTab("execution", "inspector");
    const cancelledEffectURL = page.url();
    await reload();
    await runTab("execution", "inspector");
    await page.waitForSelector("#attempt-reconciliation");
    assert.equal(page.url(), cancelledEffectURL);
    assert((await page.locator("#attempt-reconciliation").innerText()).includes("Cancelled"));
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth + 1), "external cancellation evidence overflows mobile");
    await page.screenshot({path: output + "-external-cancellation-mobile.png", fullPage: true});
    await page.setViewportSize({width: 1440, height: 1080});
    await page.screenshot({path: output + "-external-cancellation.png", fullPage: true});
    await visit(base + "/loom?q=Remote+draft");
    await page.getByRole("link", {name: /^Remote draft/}).click();
    await page.waitForSelector("#remote-submission");
    assert((await page.locator("#operation-capacity").innerText()).includes("One operation reservation is held"));
    assert((await page.locator("#remote-submission").innerText()).includes("host acknowledged"));
    await page.locator("#action-reconcile").focus();
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => document.activeElement.id === "action-confirmation-title");
    await page.getByRole("button", {name: "Confirm outcome check", exact: true}).click();
    await page.waitForFunction(() => document.querySelector("#attempt-evidence")?.textContent.includes('"Remote draft"'));
    await page.waitForSelector(".loom-heading .status-suspended");
    await reload();
    await page.waitForSelector("#remote-submission");
    assert((await page.locator("#remote-submission").innerText()).includes("host acknowledged"));
    assert((await page.locator("#operation-capacity").innerText()).includes("reservation was released"));
    await page.setViewportSize({width: 390, height: 844});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth + 1), "remote submission overflows mobile");
    await page.screenshot({path: output + "-remote-submission-mobile.png", fullPage: true});
    if (process.env.LOOM_CHECK_BUDGET === "1") {
      await page.setViewportSize({width: 1440, height: 1080});
      await visit(base + "/loom?q=Usage+report");
      await page.getByRole("link", {name: /^Usage report/}).click();
      await selectStep("draft");
      await page.waitForURL(url => url.searchParams.get("step") === "draft");
      await runTab("usage");
      await page.waitForSelector("#operation-budget");
      assert((await page.locator("#operation-budget").innerText()).includes("Unknown"));
      await page.getByRole("button", {name: "Check usage", exact: true}).focus();
      await page.keyboard.press("Enter");
      await page.waitForFunction(() => document.activeElement.id === "action-confirmation-title");
      assert((await page.locator("#action-confirmation-title").innerText()).includes("Check usage"));
      await page.getByRole("button", {name: "Confirm usage check", exact: true}).click();
      await page.waitForFunction(() => document.querySelector("#operation-budget")?.textContent.includes("7 microunits"));
      await page.waitForSelector(".loom-heading .status-waiting_for_approval");
      await runTab("execution", "inspector");
      assert((await page.locator("#attempt-evidence").innerText()).includes("Usage fixture draft"));
      assert.equal(await page.locator("#action-reconcile").count(), 0);
      await runTab("usage");
      await reload();
      await page.waitForSelector("#operation-budget");
      assert((await page.locator("#operation-budget").innerText()).includes("7 microunits"));
      await page.setViewportSize({width: 390, height: 844});
      assert(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth + 1), "budget evidence overflows mobile");
      await page.screenshot({path: output + "-budget-mobile.png", fullPage: true});
    }
    // Two fresh approval-gate runs for exact bulk selection and durable reload.
    const bulkRuns = [];
    for (let n = 0; n < 2; n++) {
      await startSampleRun();
      await page.waitForSelector(".phx-connected");
      await page.waitForSelector(".loom-heading .status-waiting_for_approval");
      bulkRuns.push(new URL(page.url()).pathname.split("/").pop());
    }
    await visit(base + "/loom");
    await page.waitForSelector("#bulk-select-" + bulkRuns[0]);
    await page.locator("#bulk-select-" + bulkRuns[0]).focus();
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => document.querySelector("#bulk-selection-count").textContent.includes("1 / 20"));
    await page.getByLabel("Search runs").fill(bulkRuns[1].slice(0, 60));
    await page.waitForURL(url => url.searchParams.get("q") === bulkRuns[1].slice(0, 60));
    await page.locator("#bulk-select-" + bulkRuns[1]).click();
    await page.locator("#bulk-preview").click();
    await page.waitForSelector("#bulk-preview-panel");
    assert.equal(await page.locator("[data-bulk-target]").count(), 2);
    await page.getByLabel("Cancellation reason", {exact: true}).fill("Browser bulk review");
    await page.waitForTimeout(1100);
    assert.equal(await page.locator("#bulk-reason").inputValue(), "Browser bulk review");
    await page.setViewportSize({width: 1440, height: 1080});
    await page.screenshot({path: output + "-bulk-preview.png", fullPage: true});
    await page.setViewportSize({width: 390, height: 844});
    await page.screenshot({path: output + "-bulk-preview-mobile.png", fullPage: true});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "bulk preview overflows mobile");
    await page.locator("#bulk-confirm-submit").focus();
    await page.keyboard.press("Enter");
    await page.waitForURL(url => !!url.searchParams.get("batch"));
    await page.waitForFunction(() => document.querySelector("#bulk-progress")?.textContent.includes("2 accepted"));
    const bulkURL = page.url();
    const batchID = new URL(bulkURL).searchParams.get("batch");
    await page.screenshot({path: output + "-bulk-results-mobile.png", fullPage: true});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "bulk outcomes overflow mobile");
    await page.evaluate(() => window.liveSocket.disconnect());
    await page.waitForTimeout(200);
    await page.evaluate(() => window.liveSocket.connect());
    await page.waitForFunction(() => document.querySelector(".phx-connected"));
    await page.waitForFunction(() => document.querySelector("#bulk-progress")?.textContent.includes("2 accepted"));
    assert.equal(new URL(page.url()).searchParams.get("batch"), batchID);
    assert.equal(await page.locator("#bulk-confirm").count(), 0);
    assert.equal(await page.locator("#bulk-continue").count(), 0);
    await reload();
    await page.waitForSelector("#bulk-results");
    assert.equal(await page.locator("[data-bulk-result]").count(), 2);
    await page.locator("#bulk-close").click();
    await page.waitForURL(url => !url.searchParams.get("batch"));
    assert.equal(await page.locator("#bulk-results").count(), 0);
    await visit(bulkURL);
    await page.waitForSelector("#bulk-results");
    assert((await page.locator("#bulk-receipt").textContent()).includes("Browser bulk review"));
    // Bulk retries start with two independently verified original attempts.
    const retryRuns = [];
    await page.setViewportSize({width: 1440, height: 1080});
    for (const name of ["First draft", "Second draft"]) {
      await visit(base + "/loom?q=" + encodeURIComponent("Bulk retry · " + name));
      await page.getByRole("link", {name: new RegExp("^Bulk retry · " + name)}).click();
      await page.waitForURL(url => url.pathname.startsWith("/loom/runs/"));
      retryRuns.push(new URL(page.url()).pathname.split("/").pop());
      await page.waitForSelector("#action-reconcile");
      await page.locator("#action-reconcile").click();
      await page.getByRole("button", {name: "Confirm outcome check", exact: true}).click();
      await page.waitForSelector("#action-retry");
    }
    await visit(base + "/loom?q=Bulk+retry");
    await page.locator("#bulk-mode-retry").focus();
    await page.keyboard.press("Enter");
    await page.waitForSelector("#bulk-retry");
    for (const id of retryRuns) await page.locator("#bulk-select-" + id).click();
    await page.locator("#bulk-preview").click();
    await page.waitForSelector("#bulk-preview-panel");
    assert.equal(await page.locator("[data-bulk-target]").count(), 2);
    const reviewedAttempts = await page.locator("[data-bulk-target]").allTextContents();
    assert(reviewedAttempts.every(text => text.includes("original attempt") && text.includes("verified safe retry")));
    await page.getByLabel("Retry reason", {exact: true}).fill("Browser verified retry review");
    await page.waitForTimeout(1100);
    assert.equal(await page.locator("#bulk-reason").inputValue(), "Browser verified retry review");
    await page.screenshot({path: output + "-bulk-retry-preview.png", fullPage: true});
    await page.setViewportSize({width: 390, height: 844});
    await page.screenshot({path: output + "-bulk-retry-preview-mobile.png", fullPage: true});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "bulk retry preview overflows mobile");
    await page.locator("#bulk-confirm-submit").focus();
    await page.keyboard.press("Enter");
    await page.waitForURL(url => !!url.searchParams.get("batch"));
    await page.waitForFunction(() => document.querySelector("#bulk-progress")?.textContent.includes("2 accepted"));
    const retryURL = page.url();
    assert((await page.locator("#bulk-receipt").innerText()).includes("admitted"));
    const originalTargets = await page.locator("[data-bulk-result]").allTextContents();
    await page.screenshot({path: output + "-bulk-retry-results-mobile.png", fullPage: true});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "bulk retry outcomes overflow mobile");
    await page.evaluate(() => window.liveSocket.disconnect());
    await page.waitForTimeout(200);
    await page.evaluate(() => window.liveSocket.connect());
    await page.waitForSelector(".phx-connected #bulk-retry");
    await page.waitForSelector("#bulk-results");
    assert.deepEqual(await page.locator("[data-bulk-result]").allTextContents(), originalTargets);
    assert.equal(page.url(), retryURL);
    await reload();
    await page.waitForSelector("#bulk-retry #bulk-results");
    assert.deepEqual(await page.locator("[data-bulk-result]").allTextContents(), originalTargets);
    assert.equal(await page.locator("#bulk-continue").count(), 0);
    assert.equal(await page.locator("#bulk-confirm").count(), 0);
    // Instance administration: frozen previews and passive historical receipts.
    await visit(base + "/loom?view=execution");
    await page.waitForSelector(".phx-connected #capacity-edit");
    const originalLimit = await page.locator("#capacity-current").getAttribute("data-limit");
    await page.locator("#capacity-edit").click();
    await page.getByLabel("Maximum local workers", {exact: true}).fill("0");
    await page.locator("#capacity-reason").fill("Browser reviewed maintenance pause");
    await page.waitForTimeout(1100);
    assert.equal(await page.locator("#capacity-reason").inputValue(), "Browser reviewed maintenance pause");
    assert.equal(await page.locator("#capacity-workers").inputValue(), "0");
    await page.locator("#capacity-preview").click();
    await page.waitForSelector("#capacity-preview-panel");
    assert((await page.locator("#capacity-preview-panel").textContent()).includes("All new local worker starts"));
    assert.equal(await page.locator("#capacity-current").getAttribute("data-limit"), originalLimit);
    await page.locator("#capacity-control").screenshot({path: output + "-capacity-preview-mobile.png"});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "capacity preview overflows mobile");
    await page.setViewportSize({width: 1440, height: 1080});
    await page.locator("#capacity-control").screenshot({path: output + "-capacity-preview.png"});
    await page.locator("#capacity-confirm").focus();
    await page.keyboard.press("Enter");
    await page.waitForURL(url => !!url.searchParams.get("capacity"));
    await page.waitForSelector('#capacity-receipt[data-limit="0"]');
    const pauseURL = page.url();
    const pausedRevision = await page.locator("#capacity-current").getAttribute("data-revision");
    await reload();
    await page.waitForSelector('.phx-connected #capacity-receipt[data-limit="0"]');
    assert.equal(await page.locator("#capacity-current").getAttribute("data-revision"), pausedRevision);
    assert.equal(await page.locator("#capacity-retry").count(), 0);
    await page.locator("#capacity-close").click();
    await page.waitForURL(url => !url.searchParams.get("capacity"));
    await page.locator("#capacity-edit").click();
    await page.locator("#capacity-workers").fill(originalLimit);
    await page.locator("#capacity-reason").fill("Browser reviewed maintenance completed");
    await page.locator("#capacity-preview").click();
    await page.locator("#capacity-confirm").click();
    await page.waitForSelector(`#capacity-receipt[data-limit="${originalLimit}"]`);
    const resumedRevision = await page.locator("#capacity-current").getAttribute("data-revision");
    await visit(pauseURL);
    await page.waitForSelector('#capacity-receipt[data-limit="0"]');
    assert.equal(await page.locator("#capacity-current").getAttribute("data-limit"), originalLimit);
    assert.equal(await page.locator("#capacity-current").getAttribute("data-revision"), resumedRevision);
    await page.evaluate(() => window.liveSocket.disconnect());
    await page.waitForTimeout(200);
    await page.evaluate(() => window.liveSocket.connect());
    await page.waitForSelector('.phx-connected #capacity-receipt[data-limit="0"]');
    assert.equal(await page.locator("#capacity-current").getAttribute("data-revision"), resumedRevision);
    assert.equal(await page.locator("#capacity-confirm").count(), 0);
    await page.locator("#capacity-control").screenshot({path: output + "-capacity-receipt.png"});
    await page.setViewportSize({width: 390, height: 844});
    await page.locator("#capacity-control").screenshot({path: output + "-capacity-receipt-mobile.png"});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "capacity receipt overflows mobile");
    // Admission administration has its own revision, draft and receipt URL.
    await page.waitForSelector(".phx-connected #outstanding-edit");
    assert.equal(await page.locator("#outstanding-current").getAttribute("data-limit"), "unlimited");
    await page.locator("#outstanding-edit").click();
    await page.locator("#outstanding-mode").selectOption("finite");
    await page.locator("#outstanding-limit").fill("0");
    await page.locator("#outstanding-reason").fill("Browser reviewed admission closure");
    await page.waitForTimeout(1100);
    assert.equal(await page.locator("#outstanding-mode").inputValue(), "finite");
    assert.equal(await page.locator("#outstanding-limit").inputValue(), "0");
    assert.equal(await page.locator("#outstanding-reason").inputValue(), "Browser reviewed admission closure");
    await page.locator("#outstanding-preview").click();
    await page.waitForSelector("#outstanding-preview-panel");
    assert((await page.locator("#outstanding-preview-panel").textContent()).includes("Newly ready operations will fail admission"));
    assert.equal(await page.locator("#outstanding-current").getAttribute("data-limit"), "unlimited");
    await page.locator("#outstanding-control").screenshot({path: output + "-outstanding-preview-mobile.png"});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "admission preview overflows mobile");
    await page.setViewportSize({width: 1440, height: 1080});
    await page.locator("#outstanding-control").screenshot({path: output + "-outstanding-preview.png"});
    await page.locator("#outstanding-confirm").focus();
    await page.keyboard.press("Enter");
    await page.waitForURL(url => !!url.searchParams.get("outstanding"));
    await page.waitForSelector('#outstanding-receipt[data-limit="0"]');
    const admissionClosedURL = page.url();
    const admissionClosedRevision = await page.locator("#outstanding-current").getAttribute("data-revision");
    assert.equal(new URL(page.url()).searchParams.get("capacity"), new URL(pauseURL).searchParams.get("capacity"));
    assert.equal(await page.locator("#capacity-current").getAttribute("data-revision"), resumedRevision);
    await reload();
    await page.waitForSelector('.phx-connected #outstanding-receipt[data-limit="0"]');
    assert.equal(await page.locator("#outstanding-current").getAttribute("data-revision"), admissionClosedRevision);
    assert.equal(await page.locator("#outstanding-retry").count(), 0);
    await page.locator("#outstanding-close").click();
    await page.waitForURL(url => !url.searchParams.get("outstanding"));
    assert.equal(new URL(page.url()).searchParams.get("capacity"), new URL(pauseURL).searchParams.get("capacity"));
    await page.locator("#outstanding-edit").click();
    await page.locator("#outstanding-limit").fill("20");
    await page.locator("#outstanding-reason").fill("Browser reviewed finite admission limit");
    await page.locator("#outstanding-preview").click();
    await page.locator("#outstanding-confirm").click();
    await page.waitForSelector('#outstanding-receipt[data-limit="20"]');
    await page.locator("#outstanding-close").click();
    await page.waitForURL(url => !url.searchParams.get("outstanding"));
    await page.locator("#outstanding-edit").click();
    await page.locator("#outstanding-mode").selectOption("unlimited");
    await page.locator("#outstanding-reason").fill("Browser reviewed removal of admission ceiling");
    await page.waitForTimeout(1100);
    assert.equal(await page.locator("#outstanding-mode").inputValue(), "unlimited");
    assert.equal(await page.locator("#outstanding-limit").inputValue(), "20");
    assert.equal(await page.locator("#outstanding-limit").isVisible(), false);
    await page.locator("#outstanding-mode").selectOption("finite");
    await page.waitForSelector("#outstanding-limit", {state: "visible"});
    assert.equal(await page.locator("#outstanding-limit").inputValue(), "20");
    await page.locator("#outstanding-mode").selectOption("unlimited");
    await page.waitForSelector("#outstanding-limit", {state: "hidden"});
    await page.locator("#outstanding-control").screenshot({path: output + "-outstanding-form.png"});
    await page.locator("#outstanding-preview").click();
    assert((await page.locator("#outstanding-preview-panel").innerText()).includes("20 → Unlimited"));
    await page.locator("#outstanding-confirm").click();
    await page.waitForSelector('#outstanding-receipt[data-limit="unlimited"]');
    const unlimitedRevision = await page.locator("#outstanding-current").getAttribute("data-revision");
    await visit(admissionClosedURL);
    await page.waitForSelector('.phx-connected #outstanding-receipt[data-limit="0"]');
    assert.equal(await page.locator("#outstanding-current").getAttribute("data-limit"), "unlimited");
    assert.equal(await page.locator("#outstanding-current").getAttribute("data-revision"), unlimitedRevision);
    await page.evaluate(() => window.liveSocket.disconnect());
    await page.waitForTimeout(200);
    await page.evaluate(() => window.liveSocket.connect());
    await page.waitForSelector('.phx-connected #outstanding-receipt[data-limit="0"]');
    assert.equal(await page.locator("#outstanding-current").getAttribute("data-revision"), unlimitedRevision);
    assert.equal(await page.locator("#outstanding-confirm").count(), 0);
    assert.equal(await page.locator("#capacity-current").getAttribute("data-revision"), resumedRevision);
    await page.locator("#outstanding-control").screenshot({path: output + "-outstanding-receipt.png"});
    await page.setViewportSize({width: 390, height: 844});
    await page.locator("#outstanding-control").screenshot({path: output + "-outstanding-receipt-mobile.png"});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "admission receipt overflows mobile");
    // Budget settings, admission capacity and worker capacity remain independent.
    await switchView("usage");
    await page.locator("#usage-budget-details > summary").click();
    await page.waitForSelector(".phx-connected #budget-edit");
    const originalBudget = await page.locator("#budget-current").getAttribute("data-limit");
    const budgetBefore = await page.locator("#budget-current").getAttribute("data-revision");
    await page.locator("#budget-edit").click();
    await page.locator("#budget-mode").selectOption("finite");
    await page.locator("#budget-limit").fill("0");
    await page.locator("#budget-reason").fill("Browser reviewed cumulative budget");
    await page.waitForTimeout(1100);
    assert.equal(await page.locator("#budget-limit").inputValue(), "0");
    assert.equal(await page.locator("#budget-reason").inputValue(), "Browser reviewed cumulative budget");
    await page.locator("#budget-preview").click();
    await page.waitForSelector("#budget-preview-panel");
    assert((await page.locator("#budget-preview-panel").innerText()).includes("Zero can admit free operations"));
    assert.equal(await page.locator("#budget-current").getAttribute("data-revision"), budgetBefore);
    await page.locator("#budget-control").screenshot({path: output + "-budget-preview-mobile.png"});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "budget preview overflows mobile");
    await page.setViewportSize({width: 1440, height: 1080});
    await page.locator("#budget-control").screenshot({path: output + "-budget-preview.png"});
    await page.locator("#budget-confirm").focus();
    await page.keyboard.press("Enter");
    await page.waitForSelector('#budget-receipt[data-limit="0"]');
    await page.waitForURL(url => !!url.searchParams.get("budget"));
    const zeroBudgetURL = page.url();
    const zeroBudgetRevision = await page.locator("#budget-current").getAttribute("data-revision");
    await reload();
    await page.waitForSelector('.phx-connected #budget-receipt[data-limit="0"]');
    assert.equal(await page.locator("#budget-current").getAttribute("data-revision"), zeroBudgetRevision);
    await page.locator("#budget-close").click();
    await page.waitForURL(url => !url.searchParams.get("budget"));
    await page.locator("#budget-edit").click();
    await page.locator("#budget-limit").fill("20");
    await page.locator("#budget-mode").selectOption("disabled");
    await page.locator("#budget-reason").fill("Browser reviewed disabled budget checks");
    await page.waitForTimeout(1100);
    assert.equal(await page.locator("#budget-limit").isVisible(), false);
    assert.equal(await page.locator('label[for="budget-limit"]').isVisible(), false);
    await page.locator("#budget-mode").selectOption("finite");
    await page.waitForSelector("#budget-limit", {state: "visible"});
    assert.equal(await page.locator("#budget-limit").inputValue(), "20");
    await page.locator("#budget-mode").selectOption("disabled");
    await page.waitForSelector("#budget-limit", {state: "hidden"});
    await page.setViewportSize({width: 390, height: 844});
    await page.locator("#budget-control").screenshot({path: output + "-budget-disabled-form-mobile.png"});
    await page.locator("#budget-preview").click();
    const disabledText = await page.locator("#budget-preview-panel").innerText();
    assert(disabledText.includes("Disabled skips both instance and workflow budget checks"));
    assert(disabledText.includes("original mode is restored"));
    assert(disabledText.includes("unknown accounting history"));
    await page.locator("#budget-confirm").click();
    await page.waitForSelector('#budget-receipt[data-limit="disabled"]');
    await page.locator("#budget-close").click();
    await page.waitForURL(url => !url.searchParams.get("budget"));
    await page.locator("#budget-edit").click();
    assert.equal(await page.locator("#budget-limit").isVisible(), false);
    await page.locator("#budget-mode").selectOption(originalBudget === "disabled" ? "disabled" : "finite");
    if (originalBudget !== "disabled") await page.locator("#budget-limit").fill(originalBudget);
    await page.locator("#budget-reason").fill("Browser restore reviewed budget");
    await page.locator("#budget-preview").click();
    await page.locator("#budget-confirm").click();
    await page.waitForSelector(`#budget-receipt[data-limit="${originalBudget}"]`);
    const restoredBudgetRevision = await page.locator("#budget-current").getAttribute("data-revision");
    await visit(zeroBudgetURL);
    await page.waitForSelector('.phx-connected #budget-receipt[data-limit="0"]');
    assert.equal(await page.locator("#budget-current").getAttribute("data-limit"), originalBudget);
    assert.equal(await page.locator("#budget-current").getAttribute("data-revision"), restoredBudgetRevision);
    await page.evaluate(() => window.liveSocket.disconnect());
    await page.waitForTimeout(200);
    await page.evaluate(() => window.liveSocket.connect());
    await page.waitForSelector('.phx-connected #budget-receipt[data-limit="0"]');
    assert.equal(await page.locator("#budget-current").getAttribute("data-revision"), restoredBudgetRevision);
    assert.equal(await page.locator("#budget-confirm").count(), 0);
    assert.equal(await page.locator("#budget-retry").count(), 0);
    await switchView("execution");
    assert.equal(await page.locator("#capacity-current").getAttribute("data-revision"), resumedRevision);
    assert.equal(await page.locator("#outstanding-current").getAttribute("data-revision"), unlimitedRevision);
    assert.equal(new URL(page.url()).searchParams.get("capacity"), new URL(pauseURL).searchParams.get("capacity"));
    assert.equal(new URL(page.url()).searchParams.get("outstanding"), new URL(admissionClosedURL).searchParams.get("outstanding"));
    await switchView("usage");
    await page.locator("#budget-control").screenshot({path: output + "-budget-receipt-mobile.png"});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "budget receipt overflows mobile");
    await page.setViewportSize({width: 1440, height: 1080});
    await page.locator("#budget-control").screenshot({path: output + "-budget-receipt.png"});
    // Recurring schedules: paused creation, reviewed commands, scoped history and passive receipts.
    await page.locator("#schedules-nav").click();
    await page.waitForSelector(".phx-connected #schedules-page");
    await page.locator("#schedule-new").click();
    await page.waitForSelector("#schedule-form");
    assert.equal(await page.locator("#schedule-grace").isVisible(), false);
    await page.locator("#schedule-misfire").selectOption("skip");
    await page.locator("#schedule-grace").fill("15");
    await page.locator("#schedule-misfire").selectOption("coalesce");
    // The form change is handled by LiveView; selectOption only dispatches it.
    await page.locator("#schedule-grace").waitFor({state: "hidden"});
    // One missed automatic slot on resume; the next is several minutes away.
    await page.locator("#schedule-interval").fill("600");
    // To the minute: Chromium drops ":00" seconds from the input's value, which
    // Playwright's fill then rejects as malformed (once a minute).
    await page.locator("#schedule-start").fill(new Date(Date.now() - 900000).toISOString().slice(0,16));
    await page.locator("#schedule-reason").fill("Review recurring local fixture");
    await page.waitForTimeout(1200);
    assert.equal(await page.locator("#schedule-reason").inputValue(), "Review recurring local fixture");
    assert.equal(await page.locator("#schedule-grace").inputValue(), "15");
    await page.locator("#schedules-page").screenshot({path: output + "-schedule-create.png"});
    await page.setViewportSize({width: 390, height: 844});
    await page.locator("#schedule-request").screenshot({path: output + "-schedule-create-mobile.png"});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "schedule form overflows mobile");
    await page.locator("#schedule-preview").click();
    await page.waitForSelector("#schedule-preview-panel");
    assert.equal(await page.locator("#schedule-detail").count(), 0, "preview created a schedule");
    assert((await page.locator("#schedule-preview-panel").textContent()).includes("Paused"));
    await page.locator("#schedule-confirm").focus();
    await page.keyboard.press("Enter");
    await page.waitForSelector('#schedule-receipt[data-operation="create_schedule"]');
    await page.waitForSelector('#schedule-detail[data-enabled="false"]');
    await page.waitForSelector("#schedule-history-empty");
    const createdScheduleURL = page.url();
    await page.locator("#schedule-close").click();
    await page.locator("#schedule-trigger").click();
    await page.locator("#schedule-reason").fill("One reviewed manual occurrence");
    await page.locator("#schedule-preview").click();
    await page.locator("#schedule-confirm").click();
    await page.waitForSelector('#schedule-receipt[data-operation="trigger_schedule"]');
    await page.waitForSelector('#schedule-occurrence-1[data-status="accepted"]');
    const triggeredScheduleURL = page.url();
    await page.locator("#schedule-occurrence-1 a").click();
    await page.waitForSelector("#workflow-graph");
    await visit(triggeredScheduleURL);
    await page.waitForSelector('.phx-connected #schedule-receipt');
    assert.equal(await page.locator(".loom-schedule-occurrence").count(), 1);
    await page.locator("#schedule-close").click();
    await page.locator("#schedule-toggle").click();
    await page.locator("#schedule-reason").fill("Enable automatic fixture");
    await page.locator("#schedule-preview").click();
    await page.locator("#schedule-confirm").click();
    await page.waitForSelector('#schedule-detail[data-enabled="true"]');
    await page.waitForSelector('#schedule-occurrence-2[data-status="accepted"]');
    const resumedScheduleURL = page.url();
    await page.locator("#schedule-close").click();
    await page.locator("#schedule-toggle").click();
    await page.locator("#schedule-reason").fill("Pause after browser qualification");
    await page.locator("#schedule-preview").click();
    await page.locator("#schedule-confirm").click();
    await page.waitForSelector('#schedule-detail[data-enabled="false"][data-revision="3"]');
    await page.waitForSelector('#schedule-receipt[data-revision="3"]');
    await page.locator("#schedules-page").screenshot({path: output + "-schedules-mobile.png"});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "schedule history overflows mobile");
    await page.setViewportSize({width: 1440, height: 1080});
    await page.locator("#schedules-page").screenshot({path: output + "-schedules.png"});
    await visit(resumedScheduleURL);
    await page.waitForSelector('.phx-connected #schedule-receipt[data-revision="2"]');
    assert.equal(await page.locator("#schedule-detail").getAttribute("data-enabled"), "false");
    await page.evaluate(() => window.liveSocket.disconnect());
    await page.waitForTimeout(200);
    await page.evaluate(() => window.liveSocket.connect());
    await page.waitForSelector('.phx-connected #schedule-receipt[data-revision="2"]');
    assert.equal(await page.locator(".loom-schedule-occurrence").count(), 2);
    assert.equal(await page.locator("#schedule-confirm").count(), 0);
    assert.equal(await page.locator("#schedule-retry").count(), 0);
    await visit(createdScheduleURL);
    await page.waitForSelector('.phx-connected #schedule-receipt[data-revision="1"]');
    assert.equal(await page.locator("#schedule-detail").getAttribute("data-revision"), "3");
    await switchWorkspace("review");
    await page.waitForURL(url => url.pathname === "/loom/schedules" && url.searchParams.get("workspace") === "review");
    await page.waitForSelector("#schedules-empty");
    assert.equal(await page.locator("#schedule-detail").count(), 0);
    assert.equal(await page.locator("#schedule-receipt").count(), 0);
    // A real new run must not move a focused row or silently enter the page.
    await page.setViewportSize({width: 1440, height: 900});
    const range = new URLSearchParams({from: new Date(Date.now() - 86400000).toISOString().slice(0, 19), to: new Date(Date.now() + 3600000).toISOString().slice(0, 19)});
    await visit(base + "/loom?" + range);
    const stableRow = page.locator("#runs-table tbody tr").first();
    const stableID = await stableRow.getAttribute("id");
    const initialIDs = await page.locator("#runs-table tbody tr").evaluateAll(rows => rows.map(row => row.id));
    await stableRow.locator("a.loom-run-name").focus();
    const beforeBox = await stableRow.boundingBox();
    const csrf = await page.locator('meta[name="csrf-token"]').getAttribute("content");
    const submitted = await context.request.post(base + "/demo/runs", {form: {_csrf_token: csrf}, maxRedirects: 0});
    assert.equal(submitted.status(), 302);
    const newID = submitted.headers().location.split("/").pop();
    await page.waitForSelector("#runs-new-results");
    assert.deepEqual(await page.locator("#runs-table tbody tr").evaluateAll(rows => rows.map(row => row.id)), initialIDs);
    assert.equal(await page.evaluate(() => document.activeElement.closest("tr")?.id), stableID);
    const afterBox = await page.locator(`#${stableID}`).boundingBox();
    assert(Math.abs(beforeBox.y - afterBox.y) < 1, "new-result notice moved the focused row");
    await page.locator("#refresh-runs").click();
    await page.waitForSelector(`#run-${newID}`);
    assert.equal(await page.locator("#runs-table tbody tr").first().getAttribute("id"), `run-${newID}`);
    await page.locator("#run-view-options summary").click();
    await page.setViewportSize({width: 390, height: 844});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "view menu overflows mobile viewport");
    await page.screenshot({path: output + "-saved-views-mobile.png", fullPage: true});
    assert.deepEqual(errors, []);
    const result = {
      result: "passed",
      browser: await browser.version(),
      budget_check: process.env.LOOM_CHECK_BUDGET === "1",
      checks: [
        "scoped browser-local saved views, portable columns, malformed storage, mobile chooser, and focused row stability under new arrivals",
        "approval-only pagination, exact decision bookmarks, current gate and candidate evidence links, passive reload/reconnect, keyboard disclosure and mobile layout",
        "bound product evidence, explicit unknown evaluation, keyboard disclosure preserved across refresh, escaped text and mobile layout",
        "recorded evaluator version, candidate fingerprint and original source attempt with keyboard disclosure and mobile layout",
        "recurring schedule paused creation, preserved forms, hidden irrelevant grace, reviewed manual and automatic runs, pause/resume, workspace isolation, mobile/keyboard and passive historical receipts",
        "independent instance budget editor, finite/zero/disabled previews, hidden disabled amount, frozen drafts, keyboard/mobile confirmation and passive historical receipts",
        "independent outstanding admission control, finite/closed/unlimited previews, keyboard/mobile confirmation, passive historical receipt reconnect/reload",
        "instance capacity preview, keyboard/mobile pause and resume, current state versus historical receipt, passive reconnect/reload",
        "bulk verified retry mode, exact attempt preview, keyboard/mobile confirmation, typed receipts and passive reconnect/reload",
        "remote submission acknowledgement, private handle, held/released operation capacity, outcome inspection and mobile reload",
        "bulk selection across filters, frozen preview, keyboard/mobile confirmation, saved outcomes and passive reconnect/reload",
        "Runs tabs, selective panels, first five rows visible at 1440x900, mobile layouts at 390px",
        "list",
        "bookmarked UTC cohort filters, authorized totals, mobile layout",
        "filtered list context, exact attempt and log filter survive detail reload, return and browser Back",
        "scope-wide executor inventory, stale health and capacity, mobile scrolling",
        "instance API telemetry, Prometheus export, keyboard disclosure persistence and mobile scrolling",
        "five run tabs preserve exact attempt and graph transform across navigation and polling",
        "original horizontal graph and inspector with history on the right at 1440x900; five mobile views fit 390px",
        "legacy artifact fragment selects Output and reveals exact-attempt evidence",
        "paused activity stays frozen with unread indication; new workflow revisions link to History without changing attempt",
        "step selection",
        "keyboard attempt selection",
        "disclosures preserve open and closed state across live refreshes",
        "host-scoped workspace and instance navigation, history, reconnect, mobile and stale action clearing",
        "keyboard artifact download with matching workflow/step/attempt, exact byte count/SHA-256, persistent file details and mobile fit",
        "exact-attempt evaluation comparison across steps, carried evidence, keyboard selection, bookmark reload, disclosure persistence and mobile layout",
        "recorded evaluation environment, observed runtime and dependency versions, declared synthetic image, comparison identities and partial inventory on mobile",
        "bookmarked attempt evidence and log search",
        "mobile attempt evidence",
        "real process activity with pre-storage redaction",
        "retained absolute token reports and workflow coverage, keyboard disclosure preserved across refresh and mobile fit",
        "pause and resume following",
        "activity reconnect without loss or duplicates",
        "activity level filtering and mobile layout",
        "zoom",
        "pan",
        "live reconnect",
        "remount",
        "mobile",
        "approval with keyboard focus",
        "rejection",
        "cancellation with reason",
        "external cancellation with keyboard confirmation, mobile and reload evidence; run remains suspended",
        "authorized outcome check, durable evidence on reconnect, no automatic resume",
        "explicit continuation with keyboard/mobile confirmation, next approval and preserved draft on reload",
        "repair limits, blocked candidates and verified satisfaction with keyboard/mobile evidence and reload",
        "delayed retry schedule and cancellation with keyboard/mobile confirmation and reload",
        "verified retry with exact confirmation, two retained attempts, keyboard/mobile and reload",
      ],
      screenshots: output,
    };
    fs.writeFileSync(output + "-browser.json", JSON.stringify(result, null, 2));
    console.log(JSON.stringify(result));
  } catch (error) {
    if (page && !page.isClosed()) {
      await page.screenshot({path: output + "-failure.png", fullPage: true}).catch(() => {});
      fs.writeFileSync(output + "-failure.json", JSON.stringify({
        url: page.url(), errors,
        body: await page.locator('body').innerText().catch(() => ''),
      }, null, 2));
    }
    throw error;
  } finally {
    await browser.close();
  }
})().catch((error) => {
  console.error(error);
  process.exit(1);
});
