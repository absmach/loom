// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Complete product journeys against the disposable PostgreSQL host.
const {chromium} = require('../packages/loom_dashboard/node_modules/playwright');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const base = process.env.LOOM_DASHBOARD_URL || 'http://127.0.0.1:4116';
const output = process.env.LOOM_SCREENSHOTS || '/tmp/loom-product-browser';
(async () => {
  const browser = await chromium.launch({headless:true, ...(process.env.CHROMIUM_PATH ? {executablePath: process.env.CHROMIUM_PATH} : {})});
  try {
    fs.mkdirSync(output, {recursive:true});
    const context = await browser.newContext({viewport:{width:1600,height:1000}});
    const page = await context.newPage();
    const errors = [];
    page.on('pageerror', e => errors.push(e.message));
    const visit = async path => { await page.goto(base + path); await page.waitForSelector('.phx-connected'); };
    const noOverflow = async () => assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), page.url());
    await visit('/loom/overview');
    await page.keyboard.press('Control+k');
    await page.locator('#loom-command-query').fill('webhook');
    assert.equal(await page.locator('#loom-command a').count(), 1);
    await page.keyboard.press('ArrowDown'); await page.keyboard.press('Enter');
    await page.waitForSelector('#webhooks-page');
    await page.keyboard.press('Control+k');
    await page.locator('#loom-command-query').fill('no-such-page');
    assert(await page.locator('[data-command-empty]').isVisible());
    await page.keyboard.press('Escape');
    assert.equal(await page.locator('#loom-command').evaluate(d => d.open), false);
    const suffix = crypto.randomBytes(5).toString('hex');
    await visit('/loom/settings?workspace=sandbox');
    const label = page.locator('#admin-form-settings input[name="admin[label]"]');
    const original = await label.inputValue();
    await label.fill('Browser sandbox ' + suffix);
    await page.locator('#admin-form-settings input[name="admin[reason]"]').fill('Verify persisted workspace settings');
    await page.locator('#admin-form-settings button').click();
    await page.locator('#admin-confirmation button').filter({hasText:'Confirm change'}).click();
    await page.getByRole('status').filter({hasText:'Change saved'}).waitFor();
    await page.reload(); await page.waitForSelector('.phx-connected');
    assert.equal(await label.inputValue(), 'Browser sandbox ' + suffix);
    await label.fill(original);
    await page.locator('#admin-form-settings input[name="admin[reason]"]').fill('Restore workspace label');
    await page.locator('#admin-form-settings button').click();
    await page.locator('#admin-confirmation button').filter({hasText:'Confirm change'}).click();
    await page.getByRole('status').filter({hasText:'Change saved'}).waitFor();
    await visit('/loom/webhooks?workspace=studio');
    if (!await page.locator('#admin-editor').getAttribute('open').then(value => value !== null)) await page.locator('#admin-editor > summary').click();
    await page.locator('#admin-form-webhooks input[name="admin[label]"]').fill('Browser hook ' + suffix);
    await page.locator('#admin-form-webhooks input[name="admin[event]"]').fill('requirements.confirmed');
    await page.locator('#admin-form-webhooks input[name="admin[reason]"]').fill('Verify signed workflow submission');
    await page.locator('#admin-form-webhooks button').click();
    await page.locator('#admin-confirmation button').filter({hasText:'Confirm change'}).click();
    const card = page.locator('[data-entry]').filter({hasText:'Browser hook ' + suffix});
    await card.waitFor();
    const id = await card.getAttribute('data-entry');
    const credentials = await (await context.request.get(base + await card.locator('a').getAttribute('href'))).json();
    await card.locator('input[name="admin[reason]"]').fill('Enable verified endpoint');
    await card.getByRole('button', {name:'Enable webhook'}).click();
    await page.locator('#admin-confirmation button').filter({hasText:'Confirm change'}).click();
    await card.getByRole('button', {name:'Disable webhook'}).waitFor();
    const body = JSON.stringify({id:'browser-'+suffix,type:'requirements.confirmed',input:{}});
    const time = String(Math.floor(Date.now()/1000));
    const signature = crypto.createHmac('sha256',credentials.signing_key).update(time+'.'+body).digest('hex');
    const delivery = () => context.request.post(base+credentials.endpoint,{data:body,headers:{'content-type':'application/json','x-loom-timestamp':time,'x-loom-signature':signature}});
    const response = await delivery(); assert.equal(response.status(),202);
    const run = (await response.json()).workflow_id;
    const duplicate = await delivery(); assert.equal(duplicate.status(),202); assert.equal((await duplicate.json()).workflow_id,run);
    await page.locator(`a[href*="${run}"]`).waitFor();
    await card.locator('input[name="admin[reason]"]').fill('Finish browser verification');
    await card.getByRole('button', {name:'Disable webhook'}).click();
    await page.locator('#admin-confirmation button').filter({hasText:'Confirm change'}).click();
    await card.getByRole('button', {name:'Enable webhook'}).waitFor();
    assert.equal((await delivery()).status(),403);
    fs.writeFileSync(`${output}/product-checkpoint.json`,JSON.stringify({id,run,body,workspace:'studio'}));
    await visit('/loom/schedules?workspace=sandbox');
    await page.locator('#schedule-new').click();
    await page.locator('#schedule-cadence').selectOption('cron');
    await page.locator('#schedule-cron').fill('0 */2 * * *');
    await page.locator('#schedule-reason').fill('Verify UTC calendar scheduling');
    await page.locator('#schedule-preview').click();
    await page.locator('#schedule-confirm').click();
    await page.locator('#schedule-detail').waitFor();
    assert.match(await page.locator('#schedule-detail').innerText(), /0 \*\/2 \* \* \*/);
    assert.match(await page.locator('#schedule-status').innerText(), /Paused/i);
    for (const width of [1600,390,320]) {
      await page.setViewportSize({width,height:1000});
      for (const route of ['overview','events','scheduled','webhooks','settings','organization']) {
        await visit('/loom/'+route+'?workspace=sandbox');
        await noOverflow();
        await page.screenshot({path:`${output}/${route}-${width}.png`,fullPage:true});
      }
      await page.getByRole('button',{name:'Search pages',exact:true}).click();
      assert(await page.locator('#loom-command-query').isVisible());
      await page.keyboard.press('Escape');
    }
    assert.deepEqual(errors, []);
    console.log('Product journeys passed: keyboard search, persisted settings, webhook creation/signing/deduplication/disable, cron creation, responsive pages.');
  } finally {await browser.close();}
})().catch(e=>{console.error(e);process.exit(1)});
