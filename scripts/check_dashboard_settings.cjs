// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Read-only server checks; appearance changes affect only the browser test context.
const {chromium} = require('../packages/loom_dashboard/node_modules/playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const base = process.env.LOOM_DASHBOARD_URL || 'http://127.0.0.1:4116';
const output = process.env.LOOM_SCREENSHOTS || '/tmp/loom-settings-browser';
(async () => {
  const browser = await chromium.launch({headless: true, ...(process.env.CHROMIUM_PATH ? {executablePath: process.env.CHROMIUM_PATH} : {})});
  try {
    fs.mkdirSync(output, {recursive: true});
    const page = await browser.newPage({viewport: {width: 1440, height: 900}});
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    const visit = async query => {
      await page.goto(`${base}/loom/settings?workspace=studio&${query}`);
      await page.waitForSelector('.phx-connected');
    };
    const select = async tab => {
      await page.locator(`#settings-section-${tab}`).click();
      await page.waitForSelector(`#settings-section-${tab}[aria-current="page"]`);
      assert.equal(new URL(page.url()).searchParams.get('workspace'), 'studio');
      assert.equal(await page.locator(`#settings-${tab}`).count(), 1);
    };
    const theme = value => page.waitForSelector(`#loom-dashboard[data-theme="${value}"]`);
    await visit('settings_tab=appearance');
    await page.locator('#settings-theme').selectOption('light');
    await theme('light');
    await page.locator('#settings-sidebar').selectOption('collapsed');
    await page.waitForSelector('#loom-dashboard[data-sidebar-collapsed="true"]');
    await page.reload(); await page.waitForSelector('.phx-connected');
    await theme('light');
    assert.equal(await page.locator('#settings-theme').inputValue(), 'light');
    assert.equal(await page.locator('#settings-sidebar').inputValue(), 'collapsed');
    await page.locator('#settings-sidebar').selectOption('expanded');
    await page.getByRole('button', {name: 'Switch to dark theme', exact: true}).click();
    assert.equal(await page.locator('#settings-theme').inputValue(), 'dark');
    // A settings patch and subsequent live polls must preserve browser preferences.
    await select('general'); await select('appearance');
    await page.waitForTimeout(2200);
    assert.equal(await page.locator('#settings-theme').inputValue(), 'dark');
    for (const width of [1440, 900, 390, 320]) {
      await page.setViewportSize({width, height: 900});
      for (const tab of ['general', 'appearance', 'access', 'integrations', 'execution', 'data', 'history']) {
        await select(tab);
        assert(await page.locator('.loom-main').evaluate(el => el.scrollWidth <= el.clientWidth), `${tab} overflows at ${width}`);
        assert.equal(await page.evaluate(() => window.scrollY), 0);
        if (['access', 'integrations', 'execution', 'data'].includes(tab)) {
          for (const href of await page.locator(`#settings-${tab} a`).evaluateAll(links => links.map(link => link.href))) {
            assert.equal(new URL(href).searchParams.get('workspace'), 'studio');
          }
        }
        if (width === 1440 || width === 390) await page.screenshot({path: `${output}/${tab}-${width}.png`});
      }
    }
    await visit('settings_tab=unknown');
    await page.waitForSelector('#settings-section-general[aria-current="page"]');
    await page.setViewportSize({width: 1440, height: 900});
    await select('access');
    await page.getByRole('link', {name: 'Manage members →'}).click();
    await page.waitForSelector('#organization-page');
    assert.equal(await page.locator('nav[aria-label="Settings sections"]').count(), 0);
    // Storage denial must be reported accurately without breaking the controls.
    const restricted = await browser.newContext();
    await restricted.addInitScript(() => {
      const get = Storage.prototype.getItem, set = Storage.prototype.setItem;
      const preferences = ['loom:theme', 'loom:sidebar:collapsed', 'loom:sidebar:width'];
      Storage.prototype.getItem = function(key) { if (preferences.includes(key)) throw new Error('Storage disabled'); return get.call(this, key); };
      Storage.prototype.setItem = function(key, value) { if (preferences.includes(key)) throw new Error('Storage disabled'); return set.call(this, key, value); };
    });
    const isolated = await restricted.newPage();
    isolated.on('pageerror', error => errors.push(error.message));
    await isolated.goto(`${base}/loom/settings?settings_tab=appearance`);
    await isolated.waitForSelector('.phx-connected');
    await isolated.locator('#settings-theme').selectOption('light');
    await isolated.waitForSelector('#loom-dashboard[data-theme="light"]');
    assert.match(await isolated.locator('#settings-preference-status').innerText(), /storage is unavailable/);
    assert.deepEqual(errors, []);
    console.log(`Settings passed: all sections, workspace links, appearance persistence, live refresh, restricted storage and four viewport sizes. Screenshots: ${output}`);
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exit(1); });
