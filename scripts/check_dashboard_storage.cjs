// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Read-only Storage checks: prepare and cancel a review, never confirm an operation.
const {chromium} = require('../packages/loom_dashboard/node_modules/playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const base = process.env.LOOM_DASHBOARD_URL || 'http://127.0.0.1:4116';
const output = process.env.LOOM_SCREENSHOTS || '/tmp/loom-storage';
(async () => {
  const browser = await chromium.launch({headless: true, ...(process.env.CHROMIUM_PATH ? {executablePath: process.env.CHROMIUM_PATH} : {})});
  try {
    fs.mkdirSync(output, {recursive: true});
    const page = await browser.newPage({viewport: {width: 1440, height: 1000}});
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    await page.goto(base + '/loom/storage');
    await page.waitForSelector('.phx-connected');
    assert.equal(await page.locator('h1').innerText(), 'Storage');
    assert.equal(await page.locator('#storage-nav').getAttribute('aria-current'), 'page');
    assert.equal(await page.locator('#storage-nav svg path').count(), 1);
    const missingIcons = await page.locator('.loom-sidebar nav .loom-nav-item').evaluateAll(links => links.filter(el => !el.querySelector('svg path') || !el.querySelector('.loom-nav-text')).map(el => el.textContent));
    assert.deepEqual(missingIcons, []);
    assert.equal(await page.locator('.loom-storage-stats .loom-stat').count(), 4);
    const layoutOrder = await page.locator('#loom-storage').evaluate(el => !!(el.compareDocumentPosition(document.querySelector('#loom-operations')) & Node.DOCUMENT_POSITION_FOLLOWING));
    assert(layoutOrder, 'Retained data precedes operator controls');
    const noOverflow = async () => assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth && document.querySelector('.loom-main').scrollWidth <= document.querySelector('.loom-main').clientWidth), `Storage overflows at ${page.viewportSize().width}px`);
    for (const theme of ['dark', 'light']) {
      if (await page.locator('#loom-dashboard').getAttribute('data-theme') !== theme) {
        await page.getByRole('button', {name: `Switch to ${theme} theme`, exact: true}).click();
      }
      for (const width of [1440, 900, 390, 320]) {
        await page.setViewportSize({width, height: 1000});
        await noOverflow();
        await page.screenshot({path: `${output}/${theme}-${width}.png`, fullPage: true});
        await page.locator('#operations-form').scrollIntoViewIfNeeded();
        await page.screenshot({path: `${output}/controls-${theme}-${width}.png`, fullPage: true});
        await page.locator('.loom-main').evaluate(el => { el.scrollTop = 0; });
      }
    }
    const reports = page.locator('#storage-diagnostics');
    assert.equal(await reports.evaluate(el => el.open), false);
    await reports.locator('summary').focus();
    await page.keyboard.press('Enter');
    assert(await reports.evaluate(el => el.open));
    await page.waitForTimeout(2500);
    assert(await reports.evaluate(el => el.open), 'Reports stay open during live refresh');
    await noOverflow();
    await page.screenshot({path: `${output}/reports-mobile.png`, fullPage: true});
    await reports.locator('summary').click();
    // This submits only a preview. No operations_confirm event is sent.
    await page.getByRole('button', {name: 'Review change', exact: true}).click();
    await page.waitForSelector('#operations-confirmation');
    assert.match(await page.locator('#operations-confirmation').innerText(), /all applications/);
    await noOverflow();
    await page.screenshot({path: `${output}/review-mobile.png`, fullPage: true});
    await page.locator('#operations-confirmation').getByRole('button', {name: 'Cancel', exact: true}).click();
    await page.waitForSelector('#operations-form');
    assert.equal(await page.locator('#operations-confirmation').count(), 0);
    await page.setViewportSize({width: 1440, height: 1000});
    await page.getByRole('button', {name: 'Collapse navigation', exact: true}).click();
    await page.waitForSelector('#loom-dashboard[data-sidebar-collapsed="true"]');
    assert(await page.locator('#storage-nav svg').isVisible());
    assert.equal(await page.locator('#storage-nav .loom-nav-text').isVisible(), false);
    assert.deepEqual(errors, []);
    console.log('Storage passed: desktop/mobile, light/dark, icon, reports, review/cancel and no overflow. No operation confirmed.');
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
