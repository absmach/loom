// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Read-only child navigation after check_dashboard_spans creates a disposable sample.
const {chromium} = require('../packages/loom_dashboard/node_modules/playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
(async () => {
  assert.equal(process.env.LOOM_DISPOSABLE_SPAN_CHECK, '1');
  const saved = JSON.parse(fs.readFileSync(process.env.LOOM_SCREENSHOTS + '.json'));
  const base = process.env.LOOM_DASHBOARD_URL;
  const browser = await chromium.launch({headless: true, executablePath: process.env.CHROMIUM_PATH});
  const errors = [];
  try {
    const page = await browser.newPage({viewport: {width: 1440, height: 1000}});
    page.on('pageerror', e => errors.push(e.message));
    const source = new URL(base + saved.route);
    source.searchParams.set('workspace', 'studio');
    source.searchParams.set('list_workspace', 'studio');
    source.searchParams.set('list_q', 'original list');
    await page.goto(source.href);
    await page.waitForSelector('.phx-connected [data-child-run]');
    assert.equal(await page.locator('[data-child-run]').count(), 2);
    assert.equal(await page.locator('[data-child-run] .loom-timing-span').count(), 0);
    const failed = page.locator('[data-child-run]').filter({hasText: 'Synthetic child · failed'});
    assert((await failed.innerText()).includes('Failed'));
    const childId = await failed.getAttribute('data-child-run');
    await failed.locator('.loom-timing-track').click();
    await page.waitForSelector('.phx-connected #parent-run-link');
    assert(new URL(page.url()).pathname.endsWith('/' + childId));
    assert.equal(new URL(page.url()).searchParams.get('workspace'), 'studio');
    assert.equal(new URL(page.url()).searchParams.get('list_q'), 'original list');
    assert((await page.locator('.loom-run-header').innerText()).includes('Failed'));
    await page.locator('#parent-run-link a').click();
    await page.waitForSelector('.phx-connected #selected-span-evidence');
    assert.equal(new URL(page.url()).searchParams.get('span'), saved.span);
    assert.equal(await page.locator('.loom-timing-grid [aria-current="true"]').getAttribute('data-timing-span'), saved.span);
    await page.locator('[data-child-run]').filter({hasText: 'Synthetic child · nested'}).getByRole('link').first().click();
    await page.waitForSelector('.phx-connected #parent-run-link');
    const nestedRoute = new URL(page.url()).pathname;
    await page.getByRole('button', {name: 'Expand all', exact: true}).click();
    await page.locator('[data-timing-step="draft"][data-timing-attempt]:not([data-timing-span])').click();
    await page.waitForSelector('[data-child-run]');
    assert.equal(await page.locator('[data-child-run]').count(), 1);
    const attempt = new URL(page.url()).searchParams.get('attempt');
    await page.locator('[data-child-run] a').first().click();
    await page.waitForSelector('.phx-connected #parent-run-link');
    await page.locator('#parent-run-link a').click();
    await page.waitForFunction(route => location.pathname === route, nestedRoute);
    await page.waitForSelector('.phx-connected [data-child-run]');
    assert.equal(new URL(page.url()).searchParams.get('attempt'), attempt);
    assert.equal(await page.locator('.loom-timing-grid [aria-current="true"]').getAttribute('data-timing-attempt'), attempt);
    await page.reload();
    await page.waitForSelector('.phx-connected [data-child-run]');
    await page.evaluate(() => window.liveSocket.disconnect());
    await page.evaluate(() => window.liveSocket.connect());
    await page.waitForSelector('.phx-connected [data-child-run]');
    await page.screenshot({path: process.env.LOOM_SCREENSHOTS + '-children.png', fullPage: true});
    await page.setViewportSize({width: 390, height: 844});
    await page.locator('#parent-run-link a').click();
    await page.waitForSelector('.phx-connected #selected-span-evidence');
    await page.locator('#back-to-graph').click();
    await page.waitForSelector('#run-detail[data-pane="graph"]');
    await page.locator('[data-child-run]').first().getByRole('link').first().click();
    await page.waitForSelector('.phx-connected #parent-run-link');
    assert.deepEqual(errors, []);
    console.log('Child and nested-run navigation, failures, exact parent evidence, reload, reconnect and mobile passed.');
  } finally { await browser.close(); }
})().catch(e => {console.error(e); process.exit(1);});
