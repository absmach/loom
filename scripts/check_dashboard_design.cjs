// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Read-only comparison evidence for the accepted dashboard concept.
// Run against the seeded example host; workflow mutations are covered separately.
const { chromium } = require('../packages/loom_dashboard/node_modules/playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const base = process.env.LOOM_DASHBOARD_URL || 'http://127.0.0.1:4116';
const output = path.join(process.env.LOOM_SCREENSHOTS || '/tmp/loom-dashboard', 'design');

(async () => {
  fs.mkdirSync(output, {recursive: true});
  const browser = await chromium.launch({headless: true, ...(process.env.CHROMIUM_PATH ? {executablePath: process.env.CHROMIUM_PATH} : {})});
  const errors = [], captures = [];
  try {
    const context = await browser.newContext({viewport: {width: 1600, height: 1100}});
    const page = await context.newPage();
    page.on('pageerror', error => errors.push(error.message));
    const visit = async route => {
      const response = await page.goto(new URL(route, base).href);
      assert.equal(response.status(), 200, route);
      await page.waitForSelector('.phx-connected');
      await page.evaluate(() => document.fonts.ready);
    };
    await visit('/loom');
    const run = await page.getByRole('link', {name: /^Product brief/}).first().getAttribute('href');
    const recovery = await page.getByRole('link', {name: /^Recovered draft/}).first().getAttribute('href');
    const detail = params => {
      const url = new URL(run, base);
      for (const [key, value] of Object.entries(params)) url.searchParams.set(key, value);
      return url.pathname + url.search;
    };
    await visit('/loom/sessions');
    const session = await page.locator('#sessions-table tbody a').first().getAttribute('href');
    const routes = {
      overview: '/loom/overview', attention: '/loom/attention', runs: '/loom',
      run: detail({tab: 'execution', step: 'draft', pane: 'graph'}),
      'run-inspector': detail({tab: 'execution', step: 'draft', pane: 'inspector'}),
      gate: detail({tab: 'execution', step: 'accept', pane: 'inspector'}),
      timeline: detail({tab: 'execution', step: 'draft', execution_view: 'timeline', pane: 'graph'}),
      logs: detail({tab: 'logs', step: 'draft'}), output: detail({tab: 'output', step: 'draft'}),
      decisions: detail({tab: 'decisions', step: 'accept'}), recovery,
      'run-usage': detail({tab: 'usage', step: 'draft'}), metrics: '/loom?view=metrics',
      sessions: '/loom/sessions', 'session-detail': session, events: '/loom/events',
      workflows: '/loom/workflows', schedules: '/loom/schedules', scheduled: '/loom/scheduled',
      webhooks: '/loom/webhooks', workers: '/loom/execution?resource_tab=workers',
      sandboxes: '/loom/execution?resource_tab=sandboxes', limits: '/loom/execution?resource_tab=capacity',
      usage: '/loom?view=usage', settings: '/loom/settings', organization: '/loom/organization'
    };
    // Disclosures are separate visual states: a tidy collapsed page does not
    // establish that the evidence, controls, and code inside are readable.
    const expanded = {
      'workflow-schema': ['workflows', '.loom-resource-schema'],
      'capacity-details': ['limits', '#capacity-cohort-details'],
      'usage-details': ['usage', '#usage-budget-details'],
      'output-json': ['output', '.loom-recorded-output'],
      'decision-evidence': ['decisions', '.loom-decision-evidence'],
      'organization-form': ['organization', '#admin-editor'],
      'run-columns': ['runs', '#run-view-options'],
      'webhook-form': ['webhooks', '#admin-editor'],
      'run-token-usage': ['run-usage', '#workflow-token-usage > details'],
      'timeline-expanded': ['timeline', '.loom-timing-group']
    };
    for (const [id, [source]] of Object.entries(expanded)) routes[id] = routes[source];
    routes['schedule-form'] = routes.schedules;
    routes['approval-confirmation'] = routes.decisions;
    const recoveryInspector = new URL(recovery, base);
    recoveryInspector.searchParams.set('pane', 'inspector');
    routes['recovery-inspector'] = recoveryInspector.pathname + recoveryInspector.search;
    for (const mode of [
      {name: 'desktop-dark', width: 1600, height: 1100, theme: 'dark'},
      {name: 'desktop-light', width: 1440, height: 1080, theme: 'light'},
      {name: 'mobile-dark', width: 390, height: 844, theme: 'dark'},
      {name: 'mobile-light', width: 390, height: 844, theme: 'light'}
    ]) {
      await page.setViewportSize({width: mode.width, height: mode.height});
      if (await page.locator('#loom-dashboard').getAttribute('data-theme') !== mode.theme) {
        await page.getByRole('button', {name: `Switch to ${mode.theme} theme`, exact: true}).click();
        await page.waitForFunction(theme => document.querySelector('#loom-dashboard').dataset.theme === theme, mode.theme);
      }
      for (const [id, route] of Object.entries(routes)) {
        await visit(route);
        if (expanded[id]) {
          const disclosure = page.locator(expanded[id][1]).first();
          assert(await disclosure.count(), `${id}: expanded evidence exists`);
          await disclosure.evaluate(node => node.open = true);
        }
        if (id === 'schedule-form') {
          await page.locator('#schedule-new').click();
          await page.locator('#schedule-form').waitFor();
        }
        if (id === 'approval-confirmation') {
          await page.locator('#action-approve').click();
          await page.locator('#action-confirmation').waitFor();
        }
        assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), `${mode.name}/${id}: document overflow`);
        assert.equal(await page.locator('.loom-error').count(), 0, `${id}: page error`);
        assert(!await page.locator('.loom-main').innerText().then(text => /Data unavailable|Resource data unavailable/.test(text)), `${id}: unavailable data`);
        if (id === 'events') {
          assert(await page.locator('#discovery-table tbody tr').count() > 0, 'Unfiltered Events must show durable events');
          assert(await page.locator('#discovery-table .loom-event-type').count() > 0, 'Event types retain semantic badges');
        }
        if (id === 'attention') assert.equal(await page.locator('#attention-summary .loom-stat').count(), 4);
        if (id === 'run') {
          assert(await page.locator('#workflow-graph').isVisible(), 'Graph is visible, including on mobile');
          const completed = page.locator('.loom-node.status-completed').first();
          assert(await completed.evaluate(node => getComputedStyle(node).backgroundColor !== getComputedStyle(node.closest('.loom-panel')).backgroundColor), 'Completed graph nodes have a semantic tint');
          assert.equal(
            await page.locator('#step-inspector > .loom-panel-title > .loom-badge').evaluate(node => getComputedStyle(node).color),
            await completed.evaluate(node => getComputedStyle(node).color),
            'Panel headings must not override the completed badge color'
          );
        }
        if (id === 'timeline' || id === 'timeline-expanded') assert(await page.locator('#execution-timeline').isVisible(), 'Timeline is visible, including on mobile');
        if (id === 'output' && mode.width > 1200) {
          const result = await page.locator('#output-result > .loom-output-layout > .loom-inspection').boundingBox();
          const evidence = await page.locator('.loom-output-evidence').boundingBox();
          assert(evidence.x > result.x + result.width, 'Output separates the result and evidence package');
        }
        if (id === 'output-json') {
          const code = page.locator('.loom-recorded-output .loom-json');
          JSON.parse(await code.innerText());
          const colors = await code.locator('.loom-json-key, .loom-json-string, .loom-json-boolean').evaluateAll(tokens => [...new Set(tokens.map(node => getComputedStyle(node).color))]);
          assert(colors.length >= 2, 'JSON tokens are colored in each theme');
        }
        if (id === 'workflows') {
          assert.equal(await page.locator('.loom-workflow-card').count(), 6);
          const sizes = await page.locator('.loom-workflow-card').evaluateAll(cards => cards.map(card => {
            const box = card.getBoundingClientRect(); return {x: box.x, y: box.y, height: box.height};
          }));
          if (mode.width > 1200) {
            assert.equal(sizes[0].y, sizes[2].y, 'Desktop library has three columns');
            assert(sizes[3].y > sizes[0].y);
            assert(sizes[0].height < 350, 'Workflow summary stays compact');
          } else {
            assert.equal(sizes[0].x, sizes[1].x);
            assert(sizes[1].y > sizes[0].y, 'Mobile library stacks cards');
          }
        }
        if (id === 'settings') {
          assert(await page.locator('.loom-admin-facts dd').evaluateAll(values => values.every(value => value.clientWidth >= 100)), 'Setting values must remain readable');
        }
        if (id === 'usage') {
          assert.equal(await page.locator('#aggregate-total').count(), 0, 'Usage starts with accounting, without duplicate run totals');
          assert.equal(await page.locator('#usage-coverage').count(), 1);
          assert.equal(await page.locator('#cohort-usage .loom-stats .loom-stat').count(), 4);
          assert.equal(await page.locator('#runs-views').count(), 0);
          assert.equal(await page.locator('#collection-filters-usage').getAttribute('open'), null);
          await page.locator('#collection-filters-usage > summary').click();
          assert(await page.getByLabel('Range from (UTC)').isVisible());
          await page.locator('#collection-filters-usage > summary').click();
          if (mode.width > 1200) {
            const stats = await page.locator('#cohort-usage .loom-stats').boundingBox();
            assert(stats.y < 350, 'Usage summaries belong near the top');
          }
        }
        if (id === 'limits') {
          assert.equal(await page.locator('.loom-control-grid > section').count(), 3);
          assert.equal(await page.locator('.loom-limit-policies tbody tr').count(), 2);
          assert.equal(await page.locator('#capacity-cohort-details').getAttribute('open'), null);
          if (mode.width > 1200) {
            const cards = await page.locator('.loom-control-grid > section').evaluateAll(nodes => nodes.map(n => n.getBoundingClientRect().y));
            assert.equal(cards[0], cards[2], 'Capacity cards share a desktop row');
          }
        }
        if (id === 'sandboxes') assert.equal(await page.getByRole('heading', {name: 'Resource observations', exact: true}).count(), 1);
        if (id === 'webhooks') assert.equal(await page.locator('.loom-integration-layout').count(), 1);
        if (id === 'workers') assert.equal(await page.locator('#worker-summary .loom-stat').count(), 4);
        if (id === 'schedules') assert.equal(await page.locator('#schedule-summary .loom-stat').count(), 4);
        const file = `${mode.name}-${id}.png`;
        await page.screenshot({path: path.join(output, file), fullPage: true});
        captures.push({id, mode: mode.name, route, file});
      }
    }
    assert.deepEqual(errors, []);
    fs.writeFileSync(path.join(output, 'validation.json'), JSON.stringify({passed: true, screens: Object.keys(routes).length, captures, errors}, null, 2) + '\n');
    fs.writeFileSync(path.join(output, 'index.html'), `<!doctype html><html lang="en"><meta charset="utf-8"><title>Loom product screen audit</title><style>body{background:#0b0e15;color:#e4e6ef;font:14px system-ui;padding:24px}main{display:grid;grid-template-columns:repeat(auto-fit,minmax(320px,1fr));gap:24px}img{width:100%;height:280px;object-fit:contain;object-position:top;background:#11151e}a{color:#b3a4ff}figure{margin:0}figcaption{padding:12px 0}</style><h1>Loom product screen audit</h1><p>Real example-host data. Desktop and mobile, in both themes, including expanded evidence. Approval and recovery mutations are qualified by the separate browser regression.</p><main>${captures.map(c => `<figure><a href="${c.file}"><img src="${c.file}" alt="${c.mode} ${c.id}"></a><figcaption>${c.id} · ${c.mode}</figcaption></figure>`).join('')}</main></html>`);
    console.log(`Design audit passed: ${captures.length} captures across ${Object.keys(routes).length} screens. ${output}`);
  } finally {
    await browser.close();
  }
})().catch(error => { console.error(error); process.exit(1); });
