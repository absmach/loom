// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Read-only UX-07 checks against the deterministic dashboard fixture.
const {chromium} = require('../packages/loom_dashboard/node_modules/playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
(async () => {
  const browser = await chromium.launch({headless: true,
    ...(process.env.CHROMIUM_PATH ? {executablePath: process.env.CHROMIUM_PATH} : {})});
  const base = process.env.LOOM_DASHBOARD_URL || 'http://localhost:4115';
  const output = process.env.LOOM_SCREENSHOTS || '/tmp/loom-ux07';
  const errors = [];
  try {
    const page = await browser.newPage({viewport: {width: 1440, height: 1080}});
    page.on('pageerror', error => errors.push(error.message));
    const visit = async url => { await page.goto(url); await page.waitForSelector('.phx-connected'); };
    const tab = async name => {
      await page.locator(`#run-tab-${name}`).click();
      await page.waitForSelector(`#run-tab-${name}[aria-current=page]`);
    };
    await visit(base + '/loom?workspace=review');
    await page.getByRole('link', {name: /^Review queue/}).click();
    await page.waitForSelector('#action-approve');
    await page.locator('#workflow-graph [data-step=accept]').click();
    await page.waitForURL(url => url.searchParams.get('step') === 'accept');
    await tab('decisions');
    assert((await page.locator('#decision-target').innerText()).includes('Rejects this workflow'));
    const decisionURL = page.url();
    const bound = page.locator('.loom-decision-evidence');
    assert(await bound.evaluate(el => !el.open));
    await bound.locator('summary').focus();
    await page.keyboard.press('Enter');
    await page.waitForTimeout(1200);
    assert(await bound.evaluate(el => el.open), 'bound evidence collapsed on refresh');
    await bound.locator('summary').click();
    await page.locator('#approval-review').screenshot({path: output + '-decision-target.png'});
    await page.setViewportSize({width: 390, height: 844});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1));
    await page.locator('#approval-review').screenshot({path: output + '-decision-target-mobile.png'});
    const candidate = page.locator('#candidate-evidence-links a').first();
    const expected = new URL(await candidate.getAttribute('href'), base);
    await candidate.click();
    await page.waitForSelector('#run-output:not([hidden]) #output-verification');
    const actual = new URL(page.url());
    for (const key of ['step', 'attempt', 'workspace']) assert.equal(actual.searchParams.get(key), expected.searchParams.get(key));
    const result = page.locator('.loom-inspection-panel').filter({has: page.locator('.loom-inspection-text')}).first();
    const raw = page.locator('.loom-recorded-output');
    assert(await result.evaluate(el => el.open), 'primary result should be expanded');
    assert(await raw.evaluate(el => !el.open), 'raw output should be secondary');
    assert((await page.locator('#output-verification').innerText()).includes('Completion does not establish'));
    assert((await page.locator('#output-verification').innerText()).includes('unknown'));
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1));
    await page.locator('#run-output').screenshot({path: output + '-output-mobile.png'});
    await result.locator('summary').click();
    await raw.locator('summary').focus();
    await page.keyboard.press('Enter');
    await page.waitForTimeout(1200);
    assert(await result.evaluate(el => !el.open), 'result reopened on refresh');
    assert(await raw.evaluate(el => el.open), 'recorded output collapsed on refresh');
    await tab('usage');
    assert((await page.locator('#operation-budget').innerText()).includes('Selected attempt'));
    await tab('output');
    assert(await raw.evaluate(el => el.open), 'tab switch lost disclosure state');
    const selectedURL = page.url();
    await page.reload();
    await page.waitForSelector('.phx-connected');
    assert.equal(new URL(page.url()).searchParams.get('attempt'), actual.searchParams.get('attempt'));
    assert(await result.evaluate(el => el.open));
    await page.evaluate(() => window.liveSocket.disconnect());
    await page.waitForTimeout(300);
    await page.evaluate(() => window.liveSocket.connect());
    await page.waitForSelector('.phx-connected');
    assert.equal(page.url(), selectedURL);
    await page.setViewportSize({width: 1440, height: 1080});
    await page.locator('#run-output').screenshot({path: output + '-output.png'});
    // Follow a cohort amount through its exact contributor to durable settlement history.
    await visit(base + '/loom?workspace=review&view=usage');
    await page.waitForSelector('#usage-contributors tbody tr');
    assert.equal((await page.locator('#usage-total strong').innerText()).trim(), '3');
    const values = await page.locator('#usage-contributors tbody tr').evaluateAll(rows => rows.map(row => Number(row.cells[3].textContent.trim())));
    assert.equal(values.reduce((sum, n) => sum + n, 0), 3);
    await page.locator('#cohort-usage').screenshot({path: output + '-usage-contributors.png'});
    await page.setViewportSize({width: 390, height: 844});
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), 'contributor table overflows document');
    await page.locator('#cohort-usage').screenshot({path: output + '-usage-contributors-mobile.png'});
    await page.locator('#usage-contributors tbody a').filter({hasText: 'draft'}).click();
    await page.waitForSelector('#usage-settlements');
    assert.equal(new URL(page.url()).searchParams.get('tab'), 'usage');
    assert.equal(new URL(page.url()).searchParams.get('step'), 'draft');
    const history = page.locator('#usage-settlements');
    assert((await history.innerText()).includes('0 → 3 microunits'));
    const correction = history.locator('details[id^="usage-correction-"]');
    await correction.locator('summary').focus();
    await page.keyboard.press('Enter');
    assert((await correction.innerText()).includes('Receipt SHA-256'));
    await page.waitForTimeout(1200);
    assert(await correction.evaluate(el => el.open), 'correction disclosure collapsed on refresh');
    const tokenDetails = page.locator('#workflow-token-usage > details');
    await tokenDetails.locator('summary').first().click();
    await page.waitForSelector('#measurement-contributors tbody tr');
    const doc = history.getByRole('link', {name: /redacted JSON/});
    const downloadWait = page.waitForEvent('download');
    await doc.click();
    const download = await downloadWait;
    const bytes = fs.readFileSync(await download.path(), 'utf8');
    const record = JSON.parse(bytes);
    assert.equal(record.attempt_id, new URL(page.url()).searchParams.get('attempt'));
    assert.equal(record.usage_history.original_usage_microunits, 0);
    assert.equal(record.usage_history.effective_usage_microunits, 3);
    assert.equal(record.usage_history.corrections.length, 1);
    for (const privateValue of ['private-ux07-correction-proof', 'receipt_ref', 'authority_ref']) assert(!bytes.includes(privateValue));
    assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), 'settlement evidence overflows mobile');
    await history.screenshot({path: output + '-settlements-mobile.png'});
    await page.setViewportSize({width: 1440, height: 1080});
    await history.screenshot({path: output + '-settlements.png'});
    await page.locator('.loom-back').click();
    await page.waitForSelector('#cohort-usage');
    assert.equal(new URL(page.url()).searchParams.get('workspace'), 'review');
    assert.equal(new URL(page.url()).searchParams.get('view'), 'usage');
    await visit(decisionURL);
    assert(await page.locator('#decision-target').isVisible());
    assert.equal(await page.locator('#action-confirmation').count(), 0);
    assert.deepEqual(errors, []);
    fs.writeFileSync(output + '-evidence.json', JSON.stringify({passed: true, checks: [
      'decision scope and consequences', 'exact candidate attempt link', 'result before raw output',
      'keyboard disclosure and refresh preservation', 'desktop/mobile overflow', 'reload and reconnect',
      'selected-attempt budget scope', 'cohort sum and exact contributor links', 'durable correction evidence and redacted download', 'no command dispatched by browser', 'no browser errors'
    ]}, null, 2));
    console.log('UX-07 evidence browser checks passed');
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
