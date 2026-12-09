// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Controlled by check_dashboard_load.py; only contacts its disposable fixture.
const { chromium } = require('../packages/loom_dashboard/node_modules/playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { performance } = require('node:perf_hooks');
const root = process.env.LOOM_LOAD_OUTPUT;
const base = process.env.LOOM_DASHBOARD_URL;
const viewers = Number(process.env.LOOM_LOAD_VIEWERS);
const seconds = Number(process.env.LOOM_LOAD_SECONDS);
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const summary = values => {
  const sorted = [...values].sort((a, b) => a - b);
  return { count: sorted.length, p50: sorted[Math.ceil(sorted.length * .5) - 1] ?? null,
    p95: sorted[Math.ceil(sorted.length * .95) - 1] ?? null, p99: sorted[Math.ceil(sorted.length * .99) - 1] ?? null, max: sorted.at(-1) ?? null };
};
async function waitFile(name, timeout = 120000) {
  const deadline = performance.now() + timeout;
  while (!fs.existsSync(path.join(root, name))) {
    if (performance.now() > deadline) throw new Error(`Timed out waiting for ${name}`);
    await sleep(100);
  }
  return JSON.parse(fs.readFileSync(path.join(root, name), 'utf8'));
}
(async () => {
  const browser = await chromium.launch({ headless: true,
    ...(process.env.CHROMIUM_PATH ? { executablePath: process.env.CHROMIUM_PATH } : {}) });
  const context = await browser.newContext({ viewport: { width: 1440, height: 1080 } });
  const errors = [];
  const ready = await waitFile('ready.json');
  const before = new Date(Date.now() + (seconds + 120) * 1000).toISOString().replace(/\.\d{3}Z$/, '');
  const params = new URLSearchParams({ workspace: 'studio', to: before });
  const pages = [];
  const initial = [];
  const interactions = [];
  try {
    await Promise.all(Array.from({length: viewers}, async (_, i) => {
      const page = await context.newPage();
      page.setDefaultTimeout(20000);
      page.on('pageerror', error => errors.push(error.message));
      await page.addInitScript(() => {
        window.loadPatches = [];
        document.addEventListener('phx:update', () => window.loadPatches.push(performance.now()));
      });
      const detail = i < Math.floor(viewers / 4);
      const started = performance.now();
      await page.goto(base + (detail ? `/loom/runs/${ready.watched[i % 2]}?workspace=studio` : `/loom?${params}`));
      await page.waitForFunction(() => window.liveSocket && document.querySelector('.phx-connected'));
      await page.waitForSelector(detail ? '#workflow-graph' : '#runs-table');
      if (!detail) {
        assert.equal(Number(await page.locator('#aggregate-total strong').innerText()), ready.initial_total);
        assert.equal(await page.locator('#runs-table').getByText(/Seed review/).count(), 0);
      }
      initial.push(performance.now() - started);
      await page.evaluate(() => { window.loadPatches = []; });
      pages[i] = {page, detail};
    }));
    fs.writeFileSync(path.join(root, 'start'), 'start');
    const index = pages.find(entry => !entry.detail)?.page;
    if (index) {
      const queries = ['Active', 'Seed studio', 'Active', 'Seed studio', ''];
      for (let n = 0; n < Math.max(5, Math.floor(seconds / 10)); n++) {
        const query = queries[n % queries.length];
        await sleep(seconds > 60 ? 9000 : 3000);
        const started = performance.now();
        await index.getByLabel('Search runs').fill(query);
        await index.waitForURL(url => (url.searchParams.get('q') || '') === query);
        await index.waitForFunction(query => {
          const rows = [...document.querySelectorAll('#runs-table tbody tr')];
          return rows.length > 0 && rows.every(row => row.innerText.includes(query));
        }, query);
        interactions.push(performance.now() - started);
      }
    }
    if (index) { await index.getByLabel('Search runs').fill(''); await index.waitForURL(url => !url.searchParams.get('q')); }
    const done = await waitFile('work-done.json', (seconds + 120) * 1000);
    if (index) {
      await index.waitForFunction(expected => Number(document.querySelector('#aggregate-total strong')?.innerText) === expected, done.total);
      assert.equal(Number(await index.locator('#usage-verified strong').innerText()), 0);
    }
    const pageSamples = [];
    for (const {page, detail} of pages) {
      assert.equal(await page.locator('.loom-error').count(), 0);
      if (detail) assert((await page.locator('.loom-heading').innerText()).includes('Completed'));
      const patches = await page.evaluate(() => window.loadPatches);
      const gaps = patches.slice(1).map((time, i) => time - patches[i]);
      const client = await context.newCDPSession(page);
      await client.send('Performance.enable');
      const {metrics} = await client.send('Performance.getMetrics');
      pageSamples.push({detail, patches: patches.length, patch_gap_ms: summary(gaps),
        js_heap_used_bytes: metrics.find(metric => metric.name === 'JSHeapUsedSize')?.value});
      await client.detach();
      console.log(JSON.stringify(pageSamples.at(-1)));
      assert(patches.length >= 8, 'viewer stopped receiving live updates');
    }
    if (index) await index.screenshot({path: path.join(root, 'loaded-dashboard.png'), fullPage: true});
    await context.close();
    fs.writeFileSync(path.join(root, 'closed'), 'closed');
    assert.deepEqual(errors, []);
    fs.writeFileSync(path.join(root, 'browser.json'), JSON.stringify({result: 'passed', browser: browser.version(),
      viewers, initial_ms: summary(initial), interaction_ms: summary(interactions), pages: pageSamples, errors}, null, 2));
  } finally {
    fs.writeFileSync(path.join(root, 'closed'), 'closed');
    await browser.close();
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
