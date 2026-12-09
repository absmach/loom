// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Read-only UX-09 journeys. Synthetic sandbox reports are installed only by the disposable fixture.
const {chromium}=require('../packages/loom_dashboard/node_modules/playwright');
const assert=require('node:assert/strict');
(async()=>{
 const browser=await chromium.launch({headless:true,...(process.env.CHROMIUM_PATH?{executablePath:process.env.CHROMIUM_PATH}:{})});
 const base=process.env.LOOM_DASHBOARD_URL;
 const output=process.env.LOOM_SCREENSHOTS||'/tmp/loom-resources';
 const errors=[];
 try {
  const page=await browser.newPage({viewport:{width:1440,height:1000}});
  page.on('pageerror',e=>errors.push(e.message));
  const visit=async path=>{await page.goto(base+path);await page.waitForSelector('.phx-connected');};
  const showNavigation=async()=>{
   if(!await page.locator('#sandboxes-nav').isVisible()) await page.getByRole('button',{name:'Open navigation',exact:true}).click();
  };
  await visit('/loom/workflows?workspace=studio');
  await page.waitForSelector('.loom-registry-entry');
  assert.equal(await page.locator('.loom-registry-entry').count(),2);
  assert((await page.locator('#service-identity').innerText()).includes('Environment: Demo'));
  const first=page.locator('.loom-registry-entry').first();
  await first.locator('summary').focus(); await page.keyboard.press('Enter');
  await page.waitForTimeout(1200);
  assert(await first.locator('details').evaluate(el=>el.open));
  await page.screenshot({path:output+'-workflows.png',fullPage:true});
  const runLink=first.locator('.loom-resource-runs a').first();
  assert.equal(await runLink.count(),1);
  await runLink.click();await page.waitForSelector('#run-tab-execution');
  assert.equal(new URL(page.url()).searchParams.get('workspace'),'studio');
  await visit('/loom/execution?workspace=studio&q=irrelevant-filter');
  await page.waitForSelector('#executor-inventory-table');
  assert((await page.locator('[data-executor="demo-healthy"]').innerText()).includes('Connected'));
  assert((await page.locator('[data-executor="demo-healthy"]').innerText()).includes('fixture.draft'));
  assert((await page.locator('[data-executor="demo-stale"]').innerText()).includes('Unknown'));
  assert.equal(await page.locator('#capacity-control').count(),0);
  await page.screenshot({path:output+'-workers.png',fullPage:true});
  await page.locator('#sandboxes-nav').focus();await page.keyboard.press('Enter');
  await page.waitForSelector('#sandboxes-table');
  assert.equal(await page.locator('#sandboxes-table tbody tr').count(),2);
  const row=page.locator('#sandboxes-table tbody tr').first();
  assert((await row.innerText()).includes('Unknown'));
  assert((await row.innerText()).includes('Last report: Requested'));
  await page.screenshot({path:output+'-sandboxes.png',fullPage:true});
  await row.locator('a').click();await page.waitForSelector('#run-tab-execution');
  assert.equal(new URL(page.url()).searchParams.get('step'),'draft');
  assert(new URL(page.url()).searchParams.get('attempt'));
  await visit('/loom/execution?workspace=studio&resource_tab=capacity&capacity=unknown-receipt&q=irrelevant-filter');
  await page.waitForSelector('#capacity-control');
  assert.equal(await page.locator('#executor-inventory').count(),0);
  assert.equal(await page.locator('#execution-cohort-total strong').innerText(),'0');
  await page.evaluate(()=>window.liveSocket.disconnect());await page.evaluate(()=>window.liveSocket.connect());
  await page.waitForSelector('.phx-connected #capacity-control');
  assert.equal(new URL(page.url()).searchParams.get('capacity'),'unknown-receipt');
  await page.screenshot({path:output+'-resource-capacity.png',fullPage:true});
  await page.setViewportSize({width:390,height:844});
  for(const path of ['/loom/workflows?workspace=studio','/loom/execution?workspace=studio','/loom/execution?workspace=studio&resource_tab=sandboxes','/loom/execution?workspace=studio&resource_tab=capacity']) {
   await visit(path);
   assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+1),path+' overflows mobile');
   await page.screenshot({path:output+'-resource-mobile-'+(new URL(page.url()).searchParams.get('resource_tab')||(path.includes('workflows')?'workflows':'workers'))+'.png',fullPage:true});
  }
  await showNavigation();
  await page.getByLabel('Workspace',{exact:true}).selectOption('review');
  await page.waitForURL(url=>url.searchParams.get('workspace')==='review');
  await showNavigation();
  await page.locator('#sandboxes-nav').click();await page.waitForSelector('#sandboxes-empty');
  assert.equal(await page.locator('#sandboxes-table').count(),0);
  await showNavigation();
  await page.getByLabel('Workspace',{exact:true}).selectOption('sandbox');
  await page.waitForSelector('#resources-status');
  assert((await page.locator('#resources-status').innerText()).includes('not configured'));
  await visit('/loom?view=execution&workspace=studio&capacity=unknown-receipt');
  await page.waitForURL(url=>url.pathname==='/loom/execution');
  assert.equal(new URL(page.url()).searchParams.get('workspace'),'studio');
  assert.equal(new URL(page.url()).searchParams.get('capacity'),'unknown-receipt');
  assert.deepEqual(errors,[]);
  console.log('Resource registry links, workers, sandbox evidence, isolation, legacy receipts, reconnect and mobile checks passed');
 }finally{await browser.close();}
})().catch(e=>{console.error(e);process.exit(1)});
