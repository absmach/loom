// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Read-only browser checks for the single PG-7 smoke workflow, before/after restart.
const { chromium } = require('../packages/loom_dashboard/node_modules/playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');

(async () => {
  const [base, output, phase] = process.argv.slice(2);
  const evidence = JSON.parse(fs.readFileSync(path.join(output, phase + '.json')));
  const browser = await chromium.launch({headless: true,
    ...(process.env.CHROMIUM_PATH ? {executablePath: process.env.CHROMIUM_PATH} : {})});
  const errors = [];
  try {
    const context = await browser.newContext({viewport: {width: 1440, height: 1080}});
    const missing = await context.request.get(base + '/pg7-missing-route', {headers: {accept: 'text/html'}});
    assert.equal(missing.status(), 404);
    assert.equal(await missing.text(), 'Not Found');
    const page = await context.newPage();
    page.setDefaultTimeout(15000);
    const network = await context.newCDPSession(page);
    await network.send('Network.enable');
    network.on('Network.responseReceived', ({response}) => {
      if (response.status >= 400) errors.push(`${response.status} ${response.url}`);
    });
    page.on('pageerror', error => errors.push(error.message));
    page.on('response', response => {
      if (response.status() >= 400) errors.push(`${response.status()} ${response.url()}`);
    });
    page.on('requestfailed', request => errors.push(`${request.failure()?.errorText} ${request.url()}`));
    await page.goto(base + '/loom');
    await page.waitForSelector('.phx-connected');
    assert.equal(await page.locator('#runs-table tbody tr').count(), 1);
    assert.equal(await page.locator('#aggregate-total strong').innerText(), '1');
    await page.getByRole('link', {name: new RegExp('^' + evidence.title)}).click();
    await page.waitForSelector('#workflow-graph');
    assert((await page.locator('.loom-heading').innerText()).includes('Completed'));
    await page.locator('[data-step="draft"]').click();
    await page.waitForSelector('#attempt-host-report');
    assert((await page.locator('#attempt-host-report').innerText()).includes('PG-7 synthetic model'));
    assert((await page.locator('#attempt-token-report').innerText()).includes('20'));
    assert.equal(await page.locator('[data-report-revision="1"]').count(), 1);
    const artifact = page.locator('#attempt-artifacts a').first();
    const response = await context.request.get(new URL(await artifact.getAttribute('href'), base).href);
    assert.equal(response.status(), 200);
    const bytes = await response.body();
    const report = JSON.parse(bytes);
    assert.equal(report.workflow_id, evidence.workflow_id);
    assert.equal(report.attempt_id, evidence.attempt_id);
    assert.equal(report.status, 'completed');
    assert.equal(report.output.draft, 'Usage fixture draft');
    const artifactFile = path.join(output, 'execution-report.json');
    if (phase === 'create') fs.writeFileSync(artifactFile, bytes, {flag: 'wx'});
    else assert.deepEqual(bytes, fs.readFileSync(artifactFile));
    await page.reload();
    await page.waitForSelector('.phx-connected #attempt-host-report');
    assert((await page.locator('#attempt-host-report').innerText()).includes('PG-7 synthetic model'));
    await page.screenshot({path: path.join(output, phase + '-desktop.png'), fullPage: true});
    await page.setViewportSize({width: 390, height: 844});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1));
    await page.screenshot({path: path.join(output, phase + '-mobile.png'), fullPage: true});
    assert.equal(await page.locator('.loom-error').count(), 0);
    assert.deepEqual(errors, []);
    fs.writeFileSync(path.join(output, phase + '-browser.json'), JSON.stringify({
      result: 'passed', browser: browser.version(), phase, url: page.url(), errors,
      artifact_sha256: crypto.createHash('sha256').update(bytes).digest('hex'),
      checks: ['one completed run', 'live connection', 'model report and history',
        'execution report download', 'reload', 'mobile layout', 'missing route returns 404', 'no browser or HTTP errors']
    }, null, 2));
  } finally {
    await browser.close();
  }
})().catch(error => {console.error(error); process.exitCode = 1;});
