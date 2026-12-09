// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Explicit span UI qualification. Creates one synthetic run only on a disposable host.
const {chromium} = require('../packages/loom_dashboard/node_modules/playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
(async () => {
  assert.equal(process.env.LOOM_DISPOSABLE_SPAN_CHECK, '1');
  const browser = await chromium.launch({headless:true, executablePath:process.env.CHROMIUM_PATH});
  const output = process.env.LOOM_SCREENSHOTS;
  const errors=[];
  try {
    const page=await browser.newPage({viewport:{width:1440,height:1000}});
    page.on('pageerror',error=>errors.push(error.message));
    const base=process.env.LOOM_DASHBOARD_URL;
    if (process.env.LOOM_SPAN_RESTART_CHECK === '1') {
      const saved=JSON.parse(fs.readFileSync(output+'.json'));
      await page.goto(base + saved.route);
      await page.waitForSelector('.phx-connected #selected-span-evidence');
      assert.equal(await page.locator('#selected-span-evidence').innerText(), saved.evidence);
      assert.equal(await page.locator('[data-span-record]').count(),4);
      assert.equal(await page.locator('.loom-timing-grid [aria-current="true"]').getAttribute('data-timing-span'),saved.span);
      assert.deepEqual(errors,[]);
      console.log('Span identity, endpoints and selection survived a fresh host VM.');
      return;
    }
    await page.goto(base+'/loom');
    await page.waitForSelector('.phx-connected');
    await page.getByRole('button',{name:/Start a sample run/}).click();
    await page.waitForSelector('.phx-connected #workflow-graph');
    await page.locator('.loom-node[data-step="draft"]').click();
    await page.locator('#execution-view-timeline').click();
    await page.getByRole('button',{name:'Expand all',exact:true}).click();
    const attempt=page.locator('[data-timing-step="draft"][data-timing-attempt]:not([data-timing-span])');
    await attempt.click();
    await page.waitForSelector('[data-span-record]');
    await page.waitForFunction(()=>document.querySelectorAll('[data-span-record]').length===4);
    const rows=page.locator('[data-span-record]');
    assert.equal(await rows.count(),4);
    await rows.locator('.is-tool').first().waitFor({timeout:15000});
    assert.equal(await rows.locator('.is-tool').count(),2);
    assert.equal(await rows.locator('.is-model').count(),1);
    assert.equal(await rows.filter({hasText:'End not reported'}).count(),1);
    const tool=rows.filter({hasText:'Tool · Failed'}).locator('[data-timing-span]');
    const span=await tool.getAttribute('data-timing-span');
    const immediate=await tool.evaluate(el=>{el.click();return {selected:el.getAttribute('aria-current'),count:document.querySelectorAll('.loom-timing-grid [aria-current="true"]').length};});
    assert.deepEqual(immediate,{selected:'true',count:1});
    await page.waitForURL(url=>url.searchParams.get('span')===span);
    await page.waitForSelector('#selected-span-evidence');
    const evidence=await page.locator('#selected-span-evidence').innerText();
    assert(evidence.includes('Failed'));
    for(const tab of ['logs','output','decisions','usage','execution']) {
      await page.locator('#run-tab-'+tab).click();
      await page.waitForURL(url=>url.searchParams.get('tab')===tab);
      assert.equal(new URL(page.url()).searchParams.get('span'),span);
    }
    await page.reload();await page.waitForSelector('.phx-connected #selected-span-evidence');
    assert.equal(await page.locator('.loom-timing-grid [aria-current="true"]').getAttribute('data-timing-span'),span);
    await page.evaluate(()=>window.liveSocket.disconnect());
    await page.evaluate(()=>window.liveSocket.connect());
    await page.waitForSelector('.phx-connected #selected-span-evidence');
    await page.locator('#execution-timeline').scrollIntoViewIfNeeded();
    await page.screenshot({path:output+'-desktop.png',fullPage:true});
    await page.setViewportSize({width:390,height:844});
    await page.locator('#back-to-graph').click();
    await page.waitForSelector('#run-detail[data-pane="graph"]');
    await page.waitForFunction(span=>document.activeElement.dataset.timingSpan===span,span);
    await tool.focus();await page.keyboard.press('Enter');
    await page.waitForSelector('#run-detail[data-pane="inspector"]');
    await page.waitForFunction(()=>document.activeElement.id==='step-inspector-title');
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth));
    await page.screenshot({path:output+'-mobile.png',fullPage:true});
    const url=new URL(page.url());
    fs.writeFileSync(output+'.json',JSON.stringify({route:url.pathname+url.search,span,evidence,errors},null,2));
    await page.setViewportSize({width:1440,height:1000});
    await page.locator('#execution-view-graph').click();
    await page.waitForURL(url=>url.searchParams.get('execution_view')==='graph');
    await page.locator('.loom-node[data-step="review"]').click();
    await page.waitForURL(url=>url.searchParams.get('step')==='review' && !url.searchParams.has('span'));
    await page.locator('#execution-view-timeline').click();
    await page.waitForURL(url=>url.searchParams.get('execution_view')==='timeline');
    await page.waitForSelector('#execution-timeline');
    assert.equal(new URL(page.url()).searchParams.get('span'),null);
    assert.equal(await rows.count(),0);
    assert.equal(await page.locator('.loom-timing-grid [aria-current="true"]').getAttribute('data-timing-step'),'review');
    assert.deepEqual(errors,[]);
    console.log('Synthetic span overlap, missing end, immediate selection, tabs, reload/reconnect, mobile focus and selection clearing passed.');
  } finally {await browser.close();}
})().catch(error=>{console.error(error);process.exitCode=1;});
