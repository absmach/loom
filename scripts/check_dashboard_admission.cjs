// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Read-only checks. The disposable runner supplies previously created hold identities.
const {chromium} = require('../packages/loom_dashboard/node_modules/playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
(async () => {
  const base = process.env.LOOM_DASHBOARD_URL;
  assert(base && process.env.LOOM_ADMISSION_FIXTURE, 'Dashboard and admission fixture required');
  const fixture = JSON.parse(fs.readFileSync(process.env.LOOM_ADMISSION_FIXTURE, 'utf8'));
  const browser = await chromium.launch({headless: true, executablePath: process.env.CHROMIUM_PATH});
  try {
    const page = await browser.newPage({viewport: {width: 1440, height: 1000}});
    const errors = [];
    page.on('pageerror', e => errors.push(e.message));
    for (const kind of ['capacity_blocked', 'budget_blocked']) {
      const item = fixture[kind];
      await page.goto(base + '/loom/attention?workspace=review&issue_kind=' + kind);
      await page.waitForSelector('.phx-connected #attention-inbox');
      const row = page.locator('#issue-' + item.issue_id);
      assert.equal(await row.getAttribute('data-workflow'), item.workflow_id);
      if (kind === 'capacity_blocked') assert.match(await row.innerText(), /resume required/);
      await row.locator('a.loom-button').click();
      await page.waitForSelector('.phx-connected #admission-hold');
      assert.equal(new URL(page.url()).searchParams.get('step'), 'draft');
      assert(new URL(page.url()).searchParams.get('attempt'));
      assert.match(await page.locator('#admission-hold').innerText(), /before dispatch/);
      assert.equal(await page.locator('#action-cancel').count(), 1);
      assert.equal(await page.locator('#action-resume').count(), kind === 'capacity_blocked' ? 1 : 0);
      const limits = new URL(await page.locator('#admission-hold-limits').getAttribute('href'), base);
      assert.equal(limits.searchParams.get('view'), kind === 'capacity_blocked' ? 'execution' : 'usage');
      assert.equal(limits.searchParams.get('workspace'), 'review');
      if (process.env.LOOM_SCREENSHOTS) await page.screenshot({path: process.env.LOOM_SCREENSHOTS + '-' + kind + '.png', fullPage: true});
      await page.setViewportSize({width: 390, height: 844});
      assert.equal(await page.evaluate(() => document.documentElement.scrollWidth > innerWidth + 1), false);
      await page.locator('.loom-back').click();
      await page.waitForSelector('.phx-connected #attention-inbox');
      assert.equal(new URL(page.url()).searchParams.get('issue_kind'), kind);
      if (process.env.LOOM_SCREENSHOTS) await page.screenshot({path: process.env.LOOM_SCREENSHOTS + '-' + kind + '-mobile.png', fullPage: true});
      await page.setViewportSize({width: 1440, height: 1000});
    }
    assert.deepEqual(errors, []);
    console.log('Admission holds: stable identities, exact attempts, current limits, safe actions, workspace return and mobile passed.');
  } finally { await browser.close(); }
})().catch(e => {console.error(e); process.exitCode = 1;});
