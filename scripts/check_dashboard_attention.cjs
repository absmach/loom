// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Read-only inbox navigation against an explicitly supplied dashboard fixture.
const {chromium} = require('../packages/loom_dashboard/node_modules/playwright');
const assert = require('node:assert/strict');
(async () => {
  const base = process.env.LOOM_DASHBOARD_URL;
  assert(base, 'LOOM_DASHBOARD_URL is required');
  const browser = await chromium.launch({headless: true, executablePath: process.env.CHROMIUM_PATH});
  try {
    const page = await browser.newPage({viewport: {width: 1440, height: 1000}});
    const errors = [];
    page.on('pageerror', e => errors.push(e.message));
    await page.goto(base + '/loom/attention?workspace=review');
    await page.waitForSelector('.phx-connected #attention-inbox');
    assert.equal(await page.locator('#attention-nav.is-active').count(), 1);
    assert.equal(await page.locator('#runs-collection').count(), 0);
    const recovery = process.env.LOOM_ATTENTION_RECOVERY_ONLY === '1';
    const kind = recovery ? 'recovery_required' : 'approval_needed';
    await page.getByRole('link', {name: recovery ? /^Recovery/ : /^Approvals/}).click();
    await page.waitForURL(u => u.searchParams.get('issue_kind') === kind);
    await page.waitForSelector('#attention-table tbody tr');
    await page.locator('#attention-table tbody tr a.loom-button').first().click();
    await page.waitForSelector(recovery ? '.phx-connected #run-detail' : '.phx-connected #run-decisions');
    if (!recovery) assert.equal(new URL(page.url()).searchParams.get('step'), 'accept');
    assert.equal(new URL(page.url()).searchParams.get('workspace'), 'review');
    await page.locator('.loom-back').click();
    await page.waitForSelector('#attention-inbox');
    assert.equal(new URL(page.url()).searchParams.get('issue_kind'), kind);
    await page.reload();
    await page.waitForSelector('.phx-connected #attention-inbox');
    await page.evaluate(() => window.liveSocket.disconnect());
    await page.evaluate(() => window.liveSocket.connect());
    await page.waitForSelector('.phx-connected #attention-inbox');
    await page.getByRole('link', {name: /^All issues/}).click();
    await page.waitForURL(u => u.searchParams.get('issue_kind') === 'all');
    if (process.env.LOOM_SCREENSHOTS) await page.screenshot({path: process.env.LOOM_SCREENSHOTS + '-attention.png', fullPage: true});
    await page.setViewportSize({width: 390, height: 844});
    const overflow = await page.evaluate(() => document.documentElement.scrollWidth > innerWidth + 1);
    assert.equal(overflow, false, 'Inbox should scroll its table, not the entire page');
    if (process.env.LOOM_SCREENSHOTS) await page.screenshot({path: process.env.LOOM_SCREENSHOTS + '-attention-mobile.png', fullPage: true});
    await page.goto(base + '/loom?workspace=review&status=waiting_for_approval');
    await page.waitForSelector('.phx-connected #runs-collection');
    assert.equal(await page.locator('#attention-inbox').count(), 0);
    assert.equal(await page.locator('#attention-nav.is-active').count(), 0);
    assert.deepEqual(errors, []);
    console.log('Attention: exact issue review, workspace/filter return, reload, reconnect, mobile and legacy status URL passed.');
  } finally { await browser.close(); }
})().catch(e => {console.error(e); process.exitCode = 1;});
