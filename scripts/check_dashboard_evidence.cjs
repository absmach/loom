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
    await visit(decisionURL);
    assert(await page.locator('#decision-target').isVisible());
    assert.equal(await page.locator('#action-confirmation').count(), 0);
    assert.deepEqual(errors, []);
    fs.writeFileSync(output + '-evidence.json', JSON.stringify({passed: true, checks: [
      'decision scope and consequences', 'exact candidate attempt link', 'result before raw output',
      'keyboard disclosure and refresh preservation', 'desktop/mobile overflow', 'reload and reconnect',
      'selected-attempt budget scope', 'no command dispatched', 'no browser errors'
    ]}, null, 2));
    console.log('UX-07 evidence browser checks passed');
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
