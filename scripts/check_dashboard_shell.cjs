// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Read-only shell checks against a running preview; never creates or changes workflows.
const { chromium } = require('../packages/loom_dashboard/node_modules/playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const base = process.env.LOOM_DASHBOARD_URL || 'http://127.0.0.1:4116';
const output = process.env.LOOM_SCREENSHOTS || '/tmp/loom-dashboard-shell';
(async () => {
  const browser = await chromium.launch({headless: true, ...(process.env.CHROMIUM_PATH ? {executablePath: process.env.CHROMIUM_PATH} : {})});
  try {
    fs.mkdirSync(output, {recursive: true});
    const context = await browser.newContext({viewport: {width: 1440, height: 1080}, colorScheme: 'light'});
    const page = await context.newPage();
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    const visit = async path => { await page.goto(base + path); await page.waitForSelector('.phx-connected'); };
    const navigate = async selector => {
      // aria-current can appear in the replacement HTML before its hook mounts.
      await page.evaluate(() => {
        window.loomShellNavigationDone = false;
        window.addEventListener('phx:page-loading-stop', () => { window.loomShellNavigationDone = true; }, {once: true});
      });
      await page.locator(selector).click();
      await page.waitForFunction(() => window.loomShellNavigationDone && document.querySelector('.phx-connected'));
    };
    const shellState = (name, value) => page.waitForFunction(([name, value]) => document.querySelector('#loom-dashboard').dataset[name] === value, [name, value]);
    const noOverflow = async () => assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth && document.querySelector('.loom-main').scrollWidth <= document.querySelector('.loom-main').clientWidth), `Page must not overflow horizontally: ${page.url()}`);
    await visit('/loom');
    await shellState('theme', 'dark'); // Dark is the default even with a light OS preference.
    const colors = () => page.locator('#loom-dashboard').evaluate(el => {
      const css = getComputedStyle(el);
      return [css.backgroundColor, css.getPropertyValue('--loom-accent').trim(), css.colorScheme];
    });
    assert.deepEqual(await colors(), ['rgb(11, 14, 21)', '#b3a4ff', 'dark']);
    await page.screenshot({path: `${output}/desktop-dark.png`, fullPage: true});
    await page.getByRole('button', {name: 'Switch to light theme', exact: true}).click();
    await shellState('theme', 'light');
    assert.deepEqual(await colors(), ['rgb(247, 248, 252)', '#6d5bd0', 'light']);
    await page.reload(); await page.waitForSelector('.phx-connected');
    await shellState('theme', 'light');
    await navigate('#sessions-nav');
    await page.waitForSelector('#sessions-nav[aria-current="page"]');
    await shellState('theme', 'light');
    await visit('/loom');
    await shellState('theme', 'light');
    assert.equal(await page.locator('.loom-sidebar').evaluate(el => el.clientWidth), 225);
    assert.equal(await page.locator('#loom-dashboard').evaluate(el => getComputedStyle(el).fontSize), '14px');
    await noOverflow();
    await page.screenshot({path: `${output}/desktop.png`, fullPage: true});
    const resize = page.getByRole('separator', {name: 'Resize navigation'});
    const sidebarWidth = () => page.locator('.loom-sidebar').evaluate(el => Math.round(el.getBoundingClientRect().width));
    const edge = await resize.boundingBox();
    await page.mouse.move(edge.x + edge.width / 2, edge.y + 200);
    await page.mouse.down();
    await page.mouse.move(edge.x + edge.width / 2 + 90, edge.y + 200, {steps: 8});
    await page.mouse.up();
    assert.equal(await sidebarWidth(), 316);
    assert.equal(await resize.getAttribute('aria-valuenow'), '316');
    await page.reload(); await page.waitForSelector('.phx-connected');
    assert.equal(await sidebarWidth(), 316, 'Dragged width survives reload');
    await navigate('#sessions-nav');
    await page.waitForSelector('#sessions-nav[aria-current="page"]');
    assert.equal(await sidebarWidth(), 316, 'Dragged width survives LiveView navigation');
    await resize.focus(); await page.keyboard.press('ArrowLeft');
    assert.equal(await sidebarWidth(), 306);
    await page.keyboard.press('Home'); assert.equal(await sidebarWidth(), 226);
    await page.keyboard.press('End'); assert.equal(await sidebarWidth(), 420);
    await noOverflow();
    await page.setViewportSize({width: 768, height: 900});
    await page.waitForFunction(() => document.querySelector('.loom-sidebar').getBoundingClientRect().width <= 346);
    await noOverflow();
    await page.setViewportSize({width: 1440, height: 1080});
    await page.waitForFunction(() => document.querySelector('.loom-sidebar').getBoundingClientRect().width === 420);
    await resize.dblclick(); assert.equal(await sidebarWidth(), 226);
    await resize.focus(); await page.keyboard.press('ArrowRight');
    assert.equal(await sidebarWidth(), 236);
    const indicator = nav => nav.evaluate(el => getComputedStyle(el).backgroundColor);
    const selectedMarker = async () => {
      const marker = await page.locator('.loom-sidebar .loom-nav-item[aria-current="page"]').evaluate(el => {
        const css = getComputedStyle(el, '::before');
        return {width: css.width, height: parseFloat(css.height), rowHeight: el.clientHeight, opacity: css.opacity, shadow: getComputedStyle(el).boxShadow};
      });
      assert.equal(marker.width, '2px');
      assert.equal(marker.opacity, '1');
      assert(marker.height > 0 && marker.height < marker.rowHeight, 'Selection marker is shorter than its row');
      assert.equal(marker.shadow, 'none', 'No full-height selection stripe');
    };
    await page.mouse.move(700, 20);
    assert.equal(await page.locator('#sessions-nav').getAttribute('aria-current'), 'page');
    const selectedColor = await indicator(page.locator('#sessions-nav'));
    await page.locator('#workflows-nav').hover();
    assert.notEqual(await indicator(page.locator('#workflows-nav')), selectedColor, 'Hover and selected navigation remain distinct');
    await selectedMarker();
    await page.screenshot({path: `${output}/sidebar-resize-accent.png`, fullPage: true});
    await page.getByRole('button', {name: 'Collapse navigation', exact: true}).click();
    await shellState('sidebarCollapsed', 'true');
    assert.equal(await resize.isVisible(), false);
    assert.equal(await page.locator('.loom-sidebar').evaluate(el => el.clientWidth), 79);
    await selectedMarker();
    await page.reload(); await page.waitForSelector('.phx-connected');
    await shellState('sidebarCollapsed', 'true');
    await navigate('#overview-nav');
    await page.waitForSelector('#overview-nav[aria-current="page"]');
    await shellState('sidebarCollapsed', 'true');
    await page.getByRole('button', {name: 'Expand navigation', exact: true}).click();
    await shellState('sidebarCollapsed', 'false');
    assert.equal(await sidebarWidth(), 236, 'Expanding restores the chosen width');
    await resize.dblclick();
    for (const section of ['overview', 'attention', 'workflows', 'execution', 'sandboxes', 'capacity', 'schedules']) {
      const nav = page.locator(`#${section}-nav`);
      if (!await nav.count()) continue;
      await navigate(`#${section}-nav`); await page.waitForSelector(`#${section}-nav[aria-current="page"]`);
      await noOverflow();
      await page.screenshot({path: `${output}/${section}.png`, fullPage: true});
    }
    await page.setViewportSize({width: 1440, height: 800});
    await visit('/loom/execution?workspace=studio&resource_tab=workers&q=shell-navigation');
    for (const section of ['capacity', 'execution', 'sandboxes', 'settings', 'organization']) {
      const nav = page.locator(`#${section}-nav`);
      await nav.scrollIntoViewIfNeeded();
      const before = await page.locator('.loom-sidebar-scroll').evaluate(el => el.scrollTop);
      assert(before > 0, 'Exercise navigation with a scrolled sidebar');
      await navigate(`#${section}-nav`);
      await page.waitForSelector(`#${section}-nav[aria-current="page"]`);
      const after = await page.locator('.loom-sidebar-scroll').evaluate(el => el.scrollTop);
      assert(Math.abs(after - before) <= 1, `${section} reset sidebar scroll from ${before} to ${after}`);
      if (['capacity', 'execution', 'sandboxes'].includes(section)) {
        assert.equal(await page.locator('#execution-tabs').count(), 0);
        assert.equal(new URL(page.url()).searchParams.get('q'), 'shell-navigation');
        assert.equal(new URL(page.url()).searchParams.get('workspace'), 'studio');
      }
    }
    // Every destination must leave the menu in place, even from a scrolled page.
    for (const viewport of [{width: 1440, height: 800}, {width: 900, height: 600}, {width: 390, height: 844}]) {
      await page.setViewportSize(viewport);
      const mobile = viewport.width <= 760;
      // New-tab handbook links have their own check_user_guide.cjs journeys.
      const labels = await page.locator('.loom-sidebar nav a:not([target="_blank"])').allTextContents();
      for (const label of labels) {
        if (mobile) await page.getByRole('button', {name: 'Open navigation', exact: true}).click();
        const link = page.locator('.loom-sidebar nav').getByRole('link', {name: label.trim(), exact: true});
        await page.locator('.loom-main').evaluate(el => { el.scrollTop = 300; });
        await link.scrollIntoViewIfNeeded();
        const position = () => page.locator('.loom-sidebar').evaluate(el => ({
          top: el.getBoundingClientRect().top,
          scroll: el.querySelector('.loom-sidebar-scroll').scrollTop,
          document: window.scrollY,
        }));
        const before = await position();
        // A selected link can be a no-op, so wait for its active state instead of an event.
        await link.click();
        await page.waitForFunction(label => [...document.querySelectorAll('.loom-sidebar nav a')]
          .some(el => el.textContent.trim() === label && el.getAttribute('aria-current') === 'page'), label.trim());
        await page.waitForTimeout(150);
        const after = await position();
        assert.deepEqual(after, before, `${label.trim()} moved the menu at ${viewport.width}px`);
        assert.equal(after.document, 0, 'The host document must not scroll around the dashboard');
        if (mobile) await shellState('navOpen', 'false');
        await noOverflow();
      }
    }
    await page.setViewportSize({width: 1440, height: 800});
    await visit('/loom/execution?resource_tab=capacity');
    const refresh = async () => {
      const before = await page.locator('#telemetry-freshness time').last().getAttribute('datetime');
      await page.waitForFunction(before => [...document.querySelectorAll('#telemetry-freshness time')].at(-1)?.getAttribute('datetime') !== before, before);
    };
    for (const id of ['capacity-cohort-details', 'api-telemetry-details']) {
      await page.locator(`#${id} > summary`).click();
      await refresh(); await refresh();
      assert(await page.locator(`#${id}`).evaluate(el => el.open), `${id} closed during refresh`);
      await page.locator(`#${id} > summary`).click();
      await refresh();
      assert.equal(await page.locator(`#${id}`).evaluate(el => el.open), false, `${id} reopened during refresh`);
    }
    await visit('/loom/overview');
    await page.locator('#overview-attention-details > summary').click();
    const observed = await page.locator('#overview-recent .loom-pagination').innerText();
    await page.waitForFunction(before => document.querySelector('#overview-recent .loom-pagination').textContent.trim() !== before, observed.trim());
    assert(await page.locator('#overview-attention-details').evaluate(el => el.open), 'Overview disclosure closed during refresh');
    await visit('/loom/settings');
    assert.equal(await page.locator('nav[aria-label="Administration"]').count(), 0);
    assert.equal(await page.locator('nav[aria-label="Settings sections"] a').count(), 7);
    assert.equal(await page.locator('#settings-page dt').filter({hasText: /^Application ID$/}).count(), 1);
    await page.screenshot({path: `${output}/settings-desktop.png`, fullPage: true});
    await page.setViewportSize({width: 1440, height: 1080});
    await visit('/loom/overview');
    await page.waitForSelector('#overview-page');
    await noOverflow();
    await page.screenshot({path: `${output}/overview-desktop.png`, fullPage: true});
    await page.locator('#overview-inbox').click();
    await page.waitForSelector('#attention-inbox');
    await visit('/loom');
    assert.deepEqual(await page.locator('#runs-views a').allTextContents(), ['All runs', 'Metrics']);
    for (const view of ['metrics', 'usage']) {
      await page.locator(view === 'usage' ? '#usage-nav' : `#runs-view-${view}`).click();
      await page.waitForSelector(view === 'usage' ? '#runs-collection[data-view="usage"]' : `#runs-view-${view}[aria-current="page"]`);
      await noOverflow();
    }
    await page.setViewportSize({width: 1024, height: 650});
    await noOverflow();
    await page.setViewportSize({width: 390, height: 844});
    await visit('/loom/overview');
    await page.waitForSelector('#overview-page');
    await noOverflow();
    await page.screenshot({path: `${output}/overview-mobile.png`, fullPage: true});
    await visit('/loom');
    await noOverflow();
    assert(await page.locator('.loom-sidebar').evaluate(el => el.inert));
    assert.equal(await resize.isVisible(), false, 'Mobile uses the drawer instead of a resize handle');
    await page.screenshot({path: `${output}/mobile.png`, fullPage: true});
    await page.getByRole('button', {name: 'Switch to dark theme', exact: true}).click();
    await shellState('theme', 'dark');
    await noOverflow();
    await page.screenshot({path: `${output}/mobile-dark.png`, fullPage: true});
    await page.getByRole('button', {name: 'Switch to light theme', exact: true}).click();
    await page.getByRole('button', {name: 'Open navigation', exact: true}).click();
    await shellState('navOpen', 'true');
    await selectedMarker();
    assert(await page.locator('.loom-main').evaluate(el => el.inert));
    assert.equal(await page.locator('[data-sidebar-toggle]').getAttribute('aria-label'), 'Close navigation');
    await page.screenshot({path: `${output}/mobile-navigation.png`});
    const lastLink = page.locator('.loom-sidebar nav a').last();
    await lastLink.focus(); await page.keyboard.press('Tab');
    assert(await page.locator('.loom-brand').evaluate(el => document.activeElement === el), 'Focus stays inside the open drawer');
    await page.keyboard.press('Escape'); await shellState('navOpen', 'false');
    assert(await page.locator('[data-sidebar-open]').evaluate(el => document.activeElement === el));
    assert.equal(await page.locator('.loom-main').evaluate(el => el.inert), false);
    await page.getByRole('button', {name: 'Open navigation', exact: true}).click();
    await page.locator('#workflows-nav').click();
    await page.waitForSelector('#workflows-nav[aria-current="page"]', {state: 'attached'});
    await shellState('navOpen', 'false');
    await noOverflow();
    await page.getByRole('button', {name: 'Open navigation', exact: true}).click();
    await page.locator('[data-sidebar-close]').click({position: {x: 375, y: 300}});
    await shellState('navOpen', 'false');
    for (const width of [320, 768]) {
      await page.setViewportSize({width, height: 740});
      for (const path of ['/loom', '/loom/sessions', '/loom/attention', '/loom/workflows', '/loom/execution', '/loom/schedules']) {
        await visit(path); await noOverflow();
      }
    }
    // Inspect a retained run when the preview has one; this remains read-only.
    await visit('/loom');
    const runLink = page.locator('#runs-table .loom-run-name').first();
    if (await runLink.count()) {
      const runPath = await runLink.getAttribute('href');
      for (const width of [1440, 390, 320]) {
        await page.setViewportSize({width, height: 900});
        await visit(runPath);
        for (const tab of ['execution', 'logs', 'output', 'decisions', 'usage']) {
          await page.locator(`#run-tab-${tab}`).click();
          await page.waitForSelector(`#run-tab-${tab}[aria-current="page"]`);
          await noOverflow();
        }
        await page.screenshot({path: `${output}/run-${width}.png`, fullPage: true});
      }
    }
    // Storage restrictions must not disable navigation.
    const restricted = await browser.newContext({viewport: {width: 1440, height: 900}});
    await restricted.addInitScript(() => {
      const get = Storage.prototype.getItem, set = Storage.prototype.setItem;
      Storage.prototype.getItem = function(key) { if (['loom:sidebar:width', 'loom:sidebar:collapsed', 'loom:theme'].includes(key)) throw new Error('Storage disabled'); return get.call(this, key); };
      Storage.prototype.setItem = function(key, value) { if (['loom:sidebar:width', 'loom:sidebar:collapsed', 'loom:theme'].includes(key)) throw new Error('Storage disabled'); return set.call(this, key, value); };
    });
    const restrictedPage = await restricted.newPage();
    await restrictedPage.goto(base + '/loom'); await restrictedPage.waitForSelector('.phx-connected');
    await restrictedPage.waitForSelector('#loom-dashboard[data-theme="dark"]');
    await restrictedPage.getByRole('button', {name: 'Switch to light theme', exact: true}).click();
    await restrictedPage.waitForSelector('#loom-dashboard[data-theme="light"]');
    await restrictedPage.getByRole('separator', {name: 'Resize navigation'}).focus();
    await restrictedPage.keyboard.press('ArrowRight');
    assert.equal(await restrictedPage.locator('.loom-sidebar').evaluate(el => el.getBoundingClientRect().width), 236);
    await restrictedPage.getByRole('button', {name: 'Collapse navigation', exact: true}).click();
    await restrictedPage.waitForSelector('#loom-dashboard[data-sidebar-collapsed="true"]');
    assert.deepEqual(errors, []);
    console.log(`Dashboard shell passed: light/dark themes, navigation, persistence, keyboard/mobile behavior, restricted storage, responsive pages. Screenshots: ${output}`);
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exit(1); });
