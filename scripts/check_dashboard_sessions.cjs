// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Read-only session qualification against fresh, disposable host fixtures.
const {chromium} = require('../packages/loom_dashboard/node_modules/playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
(async () => {
  const browser = await chromium.launch({headless:true, ...(process.env.CHROMIUM_PATH ? {executablePath:process.env.CHROMIUM_PATH} : {})});
  const base = process.env.LOOM_DASHBOARD_URL || 'http://127.0.0.1:4105';
  const output = process.env.LOOM_SCREENSHOTS || '/tmp/loom-sessions';
  const errors = [];
  try {
    const page = await browser.newPage({viewport:{width:1440,height:900}});
    page.on('pageerror', e => errors.push(e.message));
    const visit = async url => {await page.goto(url);await page.waitForSelector('.phx-connected');};
    await visit(base + '/loom/sessions?workspace=studio');
    await page.waitForSelector('#sessions-table');
    assert((await page.locator('#sessions-table').innerText()).includes('september-launch'));
    assert.equal(await page.locator('#sessions-nav').getAttribute('class').then(s=>s.includes('is-active')), true);
    await page.screenshot({path:output+'-sessions.png',fullPage:true});
    await page.getByRole('link',{name:'september-launch',exact:true}).focus();
    await page.keyboard.press('Enter');
    await page.waitForSelector('#session-runs-table');
    assert((await page.locator('#session-coverage').innerText()).includes('2 readable runs'));
    assert.equal(await page.locator('#session-runs-table tbody tr').count(),2);
    assert((await page.locator('#session-freshness').innerText()).includes('External conversation activity is not tracked'));
    const sessionURL=page.url();
    await page.screenshot({path:output+'-session-runs.png',fullPage:true});
    await page.getByRole('link',{name:'Product brief · Studio',exact:true}).click();
    await page.waitForSelector('#run-session');
    assert((await page.locator('#run-session').innerText()).includes('demo.conversation / september-launch'));
    assert.equal(new URL(page.url()).searchParams.get('return_session'),'1');
    for (const tab of ['logs','output','decisions','usage','execution']) {
      await page.locator('#run-tab-'+tab).click();
      await page.waitForSelector('#run-tab-'+tab+'[aria-current="page"]');
      assert.equal(new URL(page.url()).searchParams.get('session_id'),'september-launch');
      assert((await page.locator('.loom-back').innerText()).includes('Back to session'));
    }
    await page.reload();await page.waitForSelector('.phx-connected #run-session');
    await page.evaluate(()=>window.liveSocket.disconnect());
    await page.evaluate(()=>window.liveSocket.connect());
    await page.waitForSelector('.phx-connected #run-session');
    await page.locator('.loom-back').click();await page.waitForSelector('#session-runs-table');
    assert.equal(page.url(),sessionURL);
    await page.setViewportSize({width:390,height:844});
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+1));
    assert(await page.getByRole('region',{name:'Session runs',exact:true}).evaluate(el=>el.scrollWidth>el.clientWidth));
    await page.screenshot({path:output+'-session-runs-mobile.png',fullPage:true});
    await page.getByRole('link',{name:'Release notes · September',exact:true}).focus();
    await page.keyboard.press('Enter');await page.waitForSelector('#run-session');
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+1));
    await page.locator('#run-session a').click();await page.waitForSelector('#session-runs-table');
    await page.locator('#workspace-select').selectOption('review');
    await page.waitForSelector('#sessions-empty');
    assert.equal(new URL(page.url()).searchParams.get('session_id'),null);
    assert.equal(await page.locator('#session-runs-table').count(),0);
    await visit(sessionURL.replace('workspace=studio','workspace=review'));
    await page.waitForSelector('#sessions-error');
    assert((await page.locator('#sessions-error').innerText()).includes('no currently readable runs'));
    assert.equal(await page.locator('#session-coverage').count(),0);
    await visit(sessionURL+'&session_cursor=invalid');
    await page.waitForSelector('#sessions-error');
    assert.equal(await page.locator('#session-runs-table').count(),0);
    await page.locator('#sessions-refresh').click();await page.waitForSelector('#session-runs-table');
    await page.reload();await page.waitForSelector('.phx-connected #session-runs-table');
    assert.deepEqual(errors,[]);
    const result={result:'passed',checks:['host-declared sessions','authorized run counts and explicit freshness','run detail and all-tab return context','keyboard navigation','reload and reconnect','mobile table scrolling without document overflow','workspace isolation and selection reset','invalid cursor clears data and refresh recovers'],errors};
    fs.writeFileSync(output+'-sessions-browser.json',JSON.stringify(result,null,2));console.log(JSON.stringify(result));
  } finally {await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
