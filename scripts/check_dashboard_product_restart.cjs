// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Resume the retained signed delivery after the host process has restarted.
const {chromium} = require('../packages/loom_dashboard/node_modules/playwright');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const base = process.env.LOOM_DASHBOARD_URL;
const state = JSON.parse(fs.readFileSync(process.env.LOOM_SCREENSHOTS+'/product-checkpoint.json','utf8'));
(async () => {
  const browser = await chromium.launch({headless:true,...(process.env.CHROMIUM_PATH ? {executablePath:process.env.CHROMIUM_PATH} : {})});
  try {
    const context = await browser.newContext();
    const page = await context.newPage();
    await page.goto(`${base}/loom/webhooks?workspace=${state.workspace}`);
    await page.waitForSelector('.phx-connected');
    const card = page.locator(`[data-entry="${state.id}"]`);
    await card.getByRole('button',{name:'Enable webhook'}).waitFor();
    const credentials = await (await context.request.get(base+await card.locator('a').getAttribute('href'))).json();
    await card.locator('input[name="admin[reason]"]').fill('Verify retained endpoint after restart');
    await card.getByRole('button',{name:'Enable webhook'}).click();
    await page.locator('#admin-confirmation button').filter({hasText:'Confirm change'}).click();
    await card.getByRole('button',{name:'Disable webhook'}).waitFor();
    const time = String(Math.floor(Date.now()/1000));
    const signature = crypto.createHmac('sha256',credentials.signing_key).update(time+'.'+state.body).digest('hex');
    const response = await context.request.post(base+credentials.endpoint,{data:state.body,headers:{'content-type':'application/json','x-loom-timestamp':time,'x-loom-signature':signature}});
    assert.equal(response.status(),202);
    assert.deepEqual(await response.json(),{workflow_id:state.run,duplicate:true});
    await card.locator('input[name="admin[reason]"]').fill('Complete restart verification');
    await card.getByRole('button',{name:'Disable webhook'}).click();
    await page.locator('#admin-confirmation button').filter({hasText:'Confirm change'}).click();
    await card.getByRole('button',{name:'Enable webhook'}).waitFor();
    await page.goto(`${base}/loom/runs/${state.run}?workspace=${state.workspace}`);
    await page.waitForSelector('.phx-connected');
    assert.equal(await page.locator('.loom-error').count(),0);
    console.log('Restart passed: persisted configuration, signing authority, event binding and exact workflow.');
  } finally { await browser.close(); }
})().catch(e=>{console.error(e);process.exit(1)});
