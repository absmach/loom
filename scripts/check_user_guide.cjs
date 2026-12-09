// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Read-only browser qualification of the built-in handbook and its dashboard links.
const {chromium} = require('../packages/loom_dashboard/node_modules/playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const base = process.env.LOOM_DASHBOARD_URL || 'http://127.0.0.1:4116';
const output = process.env.LOOM_SCREENSHOTS || '/tmp/loom-user-guide';
(async () => {
  const browser = await chromium.launch({headless: true, ...(process.env.CHROMIUM_PATH ? {executablePath: process.env.CHROMIUM_PATH} : {})});
  fs.mkdirSync(output, {recursive: true});
  const errors = [];
  const observe = page => {
    page.on('pageerror', e => errors.push(e.message));
    page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()); });
  };
  try {
    const context = await browser.newContext({viewport: {width: 1440, height: 1000}});
    const app = await context.newPage(); observe(app);
    await app.goto(`${base}/loom/execution?workspace=studio&resource_tab=capacity`);
    await app.waitForSelector('.phx-connected');
    const original = app.url();
    assert.match(await app.locator('#page-guide-link').getAttribute('href'), /guide\?workspace=studio#capacity-and-limits$/);
    const popup = app.waitForEvent('popup');
    await app.locator('#page-guide-link').click();
    const guide = await popup; observe(guide);
    const external = [];
    guide.on('request', request => { if (new URL(request.url()).origin !== new URL(base).origin) external.push(request.url()); });
    await guide.waitForSelector('#guide-query', {state: 'visible'});
    assert.equal(app.url(), original, 'Reading help leaves the current view in place');
    assert.equal(new URL(guide.url()).hash, '#capacity-and-limits');
    assert.equal(await guide.locator('section.level2').count(), 23);
    assert.equal(await guide.locator('article figure img').count(), 8);
    assert.equal(await guide.locator('#guide-dashboard').getAttribute('href'), '/loom/?workspace=studio');
    await guide.goto(`${base}/loom/guide?workspace=studio`);
    await guide.waitForSelector('#guide-query', {state: 'visible'});
    await guide.locator('article img').evaluateAll(images => Promise.all(images.map(img => img.decode())));
    assert(await guide.locator('article img').evaluateAll(images => images.every(img => img.complete && img.naturalWidth > 0)));
    await guide.screenshot({path: `${output}/handbook-desktop.png`});

    // Search chapter bodies, not only their titles; safely handle markup-like input.
    await guide.locator('#guide-query').fill('fence');
    await guide.getByRole('navigation', {name: 'Guide search results'}).getByRole('link', {name: /Recovering interrupted work/}).click();
    assert.equal(new URL(guide.url()).hash, '#recovering-interrupted-work');
    await guide.locator('#guide-query').fill('<script>alert(1)</script>');
    await guide.getByRole('status').filter({hasText: 'No matching chapters'}).waitFor();
    await guide.locator('#guide-query').press('Escape');
    assert.equal(await guide.locator('#guide-query').inputValue(), '');
    await guide.locator('#guide-query').fill('capacity and limits');
    await guide.locator('#guide-query').press('Enter');
    assert.equal(new URL(guide.url()).hash, '#capacity-and-limits');
    await guide.locator('#guide-query').fill('');
    const recovery = guide.locator('.guide-toc a[href="#recovering-interrupted-work"]');
    await recovery.click();
    await guide.waitForFunction(() => Math.abs(document.querySelector('#recovering-interrupted-work').getBoundingClientRect().top - 109) < 8);
    await guide.screenshot({path: `${output}/recovery-desktop.png`});

    // Every content/TOC bookmark refers to a real destination.
    assert.deepEqual(await guide.locator('a[href^="#"]').evaluateAll(links => links.filter(link => !document.getElementById(decodeURIComponent(link.hash.slice(1)))).map(link => link.hash)), []);
    const diagram = guide.waitForEvent('popup');
    await guide.locator('#recovering-interrupted-work .diagram-link').click();
    const art = await diagram;
    await art.waitForLoadState();
    assert.equal(new URL(art.url()).pathname, '/loom/guide/recovery.svg');
    await art.close();

    for (const width of [900, 760, 390, 320]) {
      await guide.setViewportSize({width, height: 844});
      await guide.goto(`${base}/loom/guide?workspace=studio#approvals-and-decisions`);
      await guide.waitForSelector('#guide-query', {state: 'visible'});
      assert(await guide.evaluate(() => document.documentElement.scrollWidth <= innerWidth), `Guide overflow at ${width}px`);
      if (width <= 760) {
        assert.equal(await guide.locator('#guide-contents').getAttribute('open'), null);
        await guide.locator('#guide-contents summary').click();
        await guide.locator('.guide-toc a[href="#usage-and-budgets"]').click();
        assert.equal(new URL(guide.url()).hash, '#usage-and-budgets');
        assert.equal(await guide.locator('#guide-contents').getAttribute('open'), null);
        await guide.goto(`${base}/loom/guide?workspace=studio`);
        await guide.waitForSelector('#guide-query', {state: 'visible'});
        await guide.screenshot({path: `${output}/handbook-mobile-${width}.png`});
      }
    }

    await guide.setViewportSize({width: 1440, height: 1000});
    await guide.goto(`${base}/loom/guide?workspace=studio`);
    await guide.waitForSelector('#guide-print', {state: 'visible'});
    await guide.evaluate(() => { window.print = () => { window.guidePrinted = true; }; });
    await guide.locator('#guide-print').click();
    assert(await guide.evaluate(() => window.guidePrinted));
    await guide.emulateMedia({media: 'print'});
    assert.equal(await guide.locator('.guide-sidebar').isVisible(), false);
    assert.equal(await guide.locator('section.level2:visible').count(), 23);
    await guide.pdf({path: `${output}/loom-user-guide.pdf`, format: 'A4', printBackground: true});

    const basic = await browser.newContext({javaScriptEnabled: false, viewport: {width: 390, height: 844}});
    const noJS = await basic.newPage(); observe(noJS);
    await noJS.goto(`${base}/loom/guide?workspace=studio#glossary`);
    assert.equal(await noJS.locator('section.level2').count(), 23);
    assert.equal(await noJS.locator('.guide-toc a').count(), 23);
    assert.equal(await noJS.locator('#guide-search').isVisible(), false);
    assert.equal(await noJS.locator('#guide-print').isVisible(), false);
    await noJS.locator('.guide-toc a[href="#your-first-run"]').click();
    assert.equal(new URL(noJS.url()).hash, '#your-first-run');
    await basic.close();

    await app.setViewportSize({width: 1440, height: 1000});
    await app.locator('[data-command-open]').click();
    await app.locator('#loom-command-query').fill('user guide');
    assert.equal(await app.locator('[data-command-results] #user-guide-nav').count(), 0);
    assert.equal(await app.locator('[data-command-results] a[href*="/guide"]').count(), 1);
    await app.keyboard.press('Escape');
    for (const [path, chapter] of [
      ['workflows', 'workflows-runs-steps-and-attempts'], ['settings', 'settings-and-access'],
      ['webhooks', 'webhooks-and-incoming-events'], ['schedules', 'scheduled-runs-and-cron-jobs'],
      ['attention', 'needs-attention'], ['storage', 'storage-and-retention']
    ]) {
      await app.goto(`${base}/loom/${path}?workspace=studio`);
      await app.waitForSelector('.phx-connected');
      assert.equal(new URL(await app.locator('#page-guide-link').getAttribute('href'), base).hash, `#${chapter}`);
    }
    for (const width of [390, 320]) {
      await app.setViewportSize({width, height: 844});
      await app.goto(`${base}/loom/settings?workspace=studio`);
      await app.waitForSelector('.phx-connected');
      assert(await app.evaluate(() => document.documentElement.scrollWidth <= innerWidth && document.querySelector('.loom-main').scrollWidth <= document.querySelector('.loom-main').clientWidth), `Dashboard help overflow at ${width}px`);
      assert(await app.locator('#page-guide-link').isVisible());
    }
    assert.deepEqual(external, [], 'Guide assets are entirely local');
    assert.deepEqual(errors, [], 'No browser or CSP errors');
    console.log(JSON.stringify({status: 'passed', chapters: 23, diagrams: 8, output, checks: ['contextual help', 'search', 'deep links', 'mobile', 'keyboard', 'print', 'no JavaScript', 'offline assets']}, null, 2));
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
