// Render the complete design pack and verify its meaningful local interactions.
// Run from any directory. CHROMIUM_PATH can select an already installed browser.
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');
const {pathToFileURL} = require('node:url');
const {chromium} = require('../../../../packages/loom_dashboard/node_modules/playwright');
const {expect} = require('../../../../packages/loom_dashboard/node_modules/playwright/test');
const root = __dirname;
const base = pathToFileURL(path.join(root, 'index.html')).href;
const escape = value => String(value).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));

(async () => {
  const browser = await chromium.launch({headless:true,...(process.env.CHROMIUM_PATH ? {executablePath:process.env.CHROMIUM_PATH}: {})});
  const errors = [], external = [], checks = [];
  try {
    const context = await browser.newContext({viewport:{width:1600,height:1100}, reducedMotion:'reduce'});
    await context.route(/^https?:/, route => {external.push(route.request().url());return route.abort();});
    const page = await context.newPage();
    page.on('pageerror', error=>errors.push(error.message));
    const visit = async id => {await page.goto('about:blank');await page.goto(`${base}#${id}`);await page.locator('h1').waitFor();await page.evaluate(()=>document.fonts.ready);};
    await visit('overview');
    const screens = await page.evaluate(()=>window.LOOM_CONCEPT_SCREENS);
    const manifest = [];
    fs.mkdirSync(path.join(root,'screenshots'),{recursive:true});
    for (const [index, [id, label, title, caption]] of screens.entries()) {
      await visit(id);
      assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth),`Desktop overflow: ${id}`);
      const file = `screenshots/${String(index+1).padStart(2,'0')}-${id}.png`;
      await page.screenshot({path:path.join(root,file),fullPage:true});
      manifest.push({id,label,title,caption,file});
    }
    checks.push('All 22 desktop routes rendered without page overflow');
    // Navigate through the actual story controls, not direct state assignment.
    await visit('story');
    await page.getByRole('button',{name:'Start the walkthrough',exact:true}).click();
    await page.getByRole('link',{name:'Open inbox',exact:true}).click();
    await page.getByRole('link',{name:'Review candidate',exact:true}).click();
    await page.getByRole('button',{name:'Inspect Author tests',exact:true}).click();
    await expect(page.locator('main').getByText('Generated candidate c7e91b against the confirmed requirements.')).toBeVisible();
    await page.getByRole('button',{name:'Inspect Review candidate',exact:true}).click();
    await page.getByRole('link',{name:'Review candidate',exact:true}).click();
    await page.getByRole('link',{name:'Inspect candidate',exact:true}).click();
    await expect(page.getByText('12 checks passed',{exact:true})).toBeVisible();
    await page.getByRole('link',{name:'Review decision',exact:true}).click();
    await page.getByRole('button',{name:'Approve candidate',exact:true}).click();
    await page.screenshot({path:path.join(root,'screenshots/23-approval-confirmation.png'),fullPage:true});
    manifest.push({id:'confirmation',label:'Approval confirmation',title:'Review the command before committing',caption:'The confirmation preserves run, candidate, requirements and revision identity.',file:'screenshots/23-approval-confirmation.png'});
    await page.getByRole('button',{name:'Confirm approval',exact:true}).click();
    await expect(page.getByText('Approval recorded. Host acceptance is next.',{exact:true})).toBeVisible();
    await expect(page.getByRole('button',{name:'Approve candidate',exact:true})).toHaveCount(0);
    await page.getByRole('button',{name:'Simulate host acceptance',exact:true}).click();
    await expect(page.getByText('Host acceptance verified',{exact:true})).toBeVisible();
    // Let the transient status toast disappear before exporting the final state.
    await page.locator('#toast').evaluate(el=>el.classList.remove('visible'));
    await page.screenshot({path:path.join(root,'screenshots/24-accepted.png'),fullPage:true});
    manifest.push({id:'accepted',label:'Verified host acceptance',title:'Close the loop with a separate receipt',caption:'The fixture host accepts the approved candidate. Approval alone never claimed completion.',file:'screenshots/24-accepted.png'});
    await page.getByRole('link',{name:'View run history',exact:true}).click();
    await expect(page.getByText('Receipt host_rcpt_021 retained.',{exact:false})).toBeVisible();
    checks.push('Complete story: inbox → graph selection → evidence → confirmation → approval → separate host acceptance → retained history');

    await visit('decisions'); // Full reload resets fixture state.
    await expect(page.getByRole('button',{name:'Approve candidate',exact:true})).toBeVisible();
    await page.getByRole('button',{name:'Request changes',exact:true}).click();
    await page.getByRole('button',{name:'Record preview note',exact:true}).click();
    await expect(page.locator('#change-reason')).toBeVisible();
    await page.locator('#change-reason').fill('Please clarify the cross-workspace invitation assertion.');
    await page.getByRole('button',{name:'Record preview note',exact:true}).click();
    await expect(page.getByText('Review note recorded in preview',{exact:true})).toBeVisible();
    await page.getByRole('button',{name:'Close',exact:true}).click();
    await expect(page.getByRole('button',{name:'Approve candidate',exact:true})).toBeVisible();
    checks.push('Request-changes note requires input and leaves candidate unapproved; reload resets state');

    await visit('recovery');
    await expect(page.getByRole('button',{name:'Retry unavailable',exact:true})).toBeDisabled();
    await page.getByRole('button',{name:'Check host receipt',exact:true}).click();
    await expect(page.getByText('Accepted by host',{exact:true})).toBeVisible();
    await expect(page.getByRole('button',{name:'Retry unavailable',exact:true})).toBeDisabled();
    await visit('runs');
    await page.locator('#run-search').fill('8f2a');
    await expect(page.locator('tbody tr')).toHaveCount(1);
    await page.locator('#status-filter').selectOption('Failed');
    await expect(page.getByText('No illustrated runs match these filters.',{exact:false})).toBeVisible();
    await page.getByRole('button',{name:'Clear filters',exact:true}).click();
    await expect(page.locator('tbody tr')).toHaveCount(8);
    await visit('logs');
    await page.locator('#log-search').fill('artifact');
    await expect(page.locator('.log-line:visible')).toHaveCount(2);
    await page.getByRole('button',{name:'Pause following',exact:true}).click();
    await expect(page.getByRole('button',{name:'Resume following',exact:true})).toBeVisible();
    checks.push('Uncertain outcome inspection never enables blind retry; run filters, empty state and attempt log search work');

    await visit('schedules');
    await page.getByRole('button',{name:'Pause',exact:true}).click();
    await page.getByRole('button',{name:'Pause in preview',exact:true}).click();
    await expect(page.getByRole('button',{name:'Resume',exact:true})).toBeVisible();
    await visit('webhooks');
    await page.getByRole('button',{name:'Enable in preview',exact:true}).click();
    await expect(page.getByText('Enabled in preview',{exact:true})).toBeVisible();
    await visit('output');
    await page.getByRole('link',{name:/candidate-summary.json/}).click();
    const downloaded = page.waitForEvent('download');
    await page.getByRole('button',{name:'Download fixture JSON',exact:true}).click();
    const download = await downloaded;
    const data = JSON.parse(fs.readFileSync(await download.path(),'utf8'));
    assert.equal(data.fixture,true);assert.equal(data.candidate,'c7e91b');
    await page.getByRole('button',{name:'Close',exact:true}).click();
    await page.keyboard.press('Control+k');
    await page.locator('#global-search').fill('workers');
    await page.locator('#search-results').getByRole('link',{name:'Workers Open →',exact:true}).click();
    assert.equal(new URL(page.url()).hash,'#workers');
    checks.push('Schedule confirmation, webhook preview toggle, downloaded fixture JSON and keyboard search work');

    await page.setViewportSize({width:390,height:844});
    for (const [id] of screens) {
      await visit(id);
      assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth),`Mobile overflow: ${id}`);
    }
    await visit('overview');
    await page.getByRole('button',{name:'Toggle navigation',exact:true}).click();
    await page.locator('#sidebar').getByRole('link',{name:'Runs',exact:true}).click();
    await expect(page.locator('h1').getByText('Runs',{exact:true})).toBeVisible();
    assert(!await page.locator('body').evaluate(el=>el.classList.contains('menu-open')));
    await page.screenshot({path:path.join(root,'screenshots/25-mobile-runs.png'),fullPage:true});
    manifest.push({id:'mobile',label:'Mobile runs',title:'Investigation on a smaller screen',caption:'Navigation becomes a drawer. Dense tables scroll within their panel without widening the page.',file:'screenshots/25-mobile-runs.png'});
    checks.push('All 22 routes fit 390px; mobile navigation opens, navigates and closes');
    assert.deepEqual(errors,[]);assert.deepEqual(external,[]);

    fs.writeFileSync(path.join(root,'screens.json'),JSON.stringify(manifest,null,2)+'\n');
    const gallery = `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Loom — User story and dashboard mockups</title><style>
    @font-face{font-family:DM;src:url(assets/dm-sans.ttf)}*{box-sizing:border-box}body{margin:0;background:#090c12;color:#e7ebf4;font:14px/1.6 DM,system-ui,sans-serif}a{color:#c4b4ff}a:focus-visible{outline:3px solid #c4b4ff;outline-offset:4px}.sheet{width:1122px;height:793px;padding:28px 40px;margin:30px auto;background:#11151e;break-after:page;position:relative;overflow:hidden}.sheet:last-child{break-after:auto}.top{display:flex;justify-content:space-between;color:#a6afc1;font-size:10px;letter-spacing:1px;margin-bottom:10px}.brand{font-size:24px;color:#e4ddfa;letter-spacing:-1px}.sheet h1{font-size:27px;line-height:1.2;font-weight:400;letter-spacing:-.7px;margin:0 0 6px}.sheet p{font-size:12px;color:#a6afc1;margin:0 0 14px}.image{height:594px;background:#0b0e15;border:1px solid #30394b;border-radius:7px;display:flex;justify-content:center;align-items:center}.image img{width:100%;height:100%;object-fit:contain}.sheet footer{display:flex;justify-content:space-between;position:absolute;left:40px;right:40px;bottom:20px;font-size:10px;color:#a6afc1}.cover h1{font-size:46px;line-height:1.2;max-width:780px;margin:40px 0 25px}.cover .story{font-size:19px;line-height:1.8;max-width:880px;color:#d1d7e3}.steps{display:grid;grid-template-columns:repeat(3,1fr);gap:15px;margin:30px 0}.step{padding:20px;border:1px solid #323748;border-radius:7px}.step b{font-size:13px;color:#c4b4ff;font-weight:400}.step p{font-size:12px;margin:8px 0 0}.cover .note{font-size:12px;max-width:900px}.links{margin-top:25px;display:flex;gap:25px;font-size:13px}@page{size:A4 landscape;margin:0}@media print{body{background:#11151e}.sheet{margin:0;width:297mm;height:210mm;print-color-adjust:exact;-webkit-print-color-adjust:exact}.links{display:none}}@media screen and (max-width:1150px){.sheet{width:calc(100% - 24px);height:auto;margin:12px;padding:22px;overflow:visible}.sheet footer{position:static;margin-top:20px}.image{height:auto;aspect-ratio:1.75}.cover h1{font-size:32px}.cover .story{font-size:16px}.steps{grid-template-columns:1fr}.top{gap:12px}.sheet h1{font-size:24px}.links{flex-wrap:wrap}}
    </style></head><body><section class="sheet cover"><div class="top"><span class="brand">loom</span><span>DASHBOARD CONCEPT · OCTOBER 1, 2026</span></div><h1>One operator.<br>A complete view of the work.</h1><p class="story">As Maya, Orbit’s platform operator, I want to understand why an agentic workflow is waiting, inspect its exact candidate and record a scoped approval, so that Lydian can accept the right test suite with an auditable outcome.</p><div class="steps">${[['01 · Orient','Open the overview and find a candidate requiring attention.'],['02 · Investigate','Read the graph, timeline, logs and candidate evidence.'],['03 · Review','Bind approval to run_8f2a, candidate c7e91b and revision 17.'],['04 · Record','Keep a decision receipt. Approval is not host acceptance.'],['05 · Verify','Observe a separate host receipt before calling the workflow complete.'],['06 · Operate','Inspect schedules, resources, capacity and usage in the same workspace.']].map(([t,p])=>`<div class="step"><b>${t}</b><p>${p}</p></div>`).join('')}</div><p class="note">Design direction: graphite, lavender, precise status color and persistent operational context. Inspired by the supplied Hatchet navigation and the local Lys/Lydian story approach. All data is fictional. New administrative and integration surfaces are proposals; this pack does not claim production feature parity.</p><div class="links"><a href="index.html#story">Open interactive walkthrough →</a><a href="loom-dashboard-concept.pdf">Download PDF →</a></div><footer><span>1 user story · 22 screens · 2 decision states · 1 mobile view</span><span>Concept for review</span></footer></section>${manifest.map((s,i)=>`<section class="sheet"><div class="top"><span class="brand">loom</span><span>${escape(s.label).toUpperCase()} · FICTIONAL DATA</span></div><h1>${escape(s.title)}</h1><p>${escape(s.caption)}</p><a class="image" href="${s.file}" aria-label="Open full resolution: ${escape(s.title)}"><img src="${s.file}" alt="${escape(s.title+': '+s.caption)}"></a><footer><span><a href="index.html#${screens.some(x=>x[0]===s.id)?s.id:s.id==='mobile'?'runs':'decisions'}">Open interactive concept ↗</a></span><span>${String(i+1).padStart(2,'0')} / ${manifest.length}</span></footer></section>`).join('')}</body></html>`;
    fs.writeFileSync(path.join(root,'gallery.html'),gallery);
    await page.setViewportSize({width:1200,height:900});
    await page.goto(pathToFileURL(path.join(root,'gallery.html')).href);
    await page.evaluate(()=>document.fonts.ready);
    assert(await page.evaluate(()=>[...document.images].every(i=>i.complete&&i.naturalWidth>0)));
    await page.emulateMedia({media:'print'});
    const overlaps=await page.evaluate(()=>[...document.querySelectorAll('.sheet')].filter(s=>{const content=s.querySelector('.image')||s.querySelector('.note');return content.getBoundingClientRect().bottom>s.querySelector('footer').getBoundingClientRect().top;}).length);
    assert.equal(overlaps,0,'Gallery content overlaps a page footer');
    await page.pdf({path:path.join(root,'loom-dashboard-concept.pdf'),preferCSSPageSize:true,printBackground:true});
    await page.emulateMedia({media:'screen'});
    await page.setViewportSize({width:390,height:844});
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth),'Mobile gallery overflow');
    checks.push('25 PNG mockups, responsive gallery and 26-page landscape PDF generated; images and print footer bounds checked');
    fs.writeFileSync(path.join(root,'validation.json'),JSON.stringify({checks,browserErrors:errors,externalRequests:external},null,2)+'\n');
    console.log(checks.join('\n'));
  } finally {await browser.close();}
})().catch(error=>{console.error(error);process.exitCode=1;});
