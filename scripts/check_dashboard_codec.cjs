// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Browser check of dashboard payload decoding: a page using the dashboard's
// hooks.js shows an encrypted JSON block, a codec server on another origin
// (createCodecServer from the JavaScript SDK) holds the key, and the block must
// show the plaintext, survive a LiveView-style re-render from cache, and flag a
// failing endpoint. Run: node scripts/check_dashboard_codec.cjs
const { chromium } = require("../packages/loom_dashboard/node_modules/playwright");
const assert = require("node:assert/strict");
const http = require("node:http");
const fs = require("node:fs");
const path = require("node:path");

const root = path.resolve(__dirname, "..");

(async () => {
  const { aesGcmCodec, createCodecServer, toNodeHandler } = await import(
    path.join(root, "packages/loom_js/src/index.js")
  );
  const codec = aesGcmCodec({ keys: { k1: new Uint8Array(32).map((_, i) => i) }, current: "k1" });
  const sealed = await codec.encode({ ssn: "123-45-6789", note: "<b>not markup</b>" });
  const listen = server => new Promise(resolve => server.listen(0, "127.0.0.1", () => resolve(server.address().port)));

  let failing = false;
  let decodeRequests = 0;
  let decode, page, pageOrigin, codecPort;
  const codecServer = http.createServer((req, res) => {
    if (req.method === "POST") decodeRequests += 1;
    if (failing && req.method === "POST") {
      res.writeHead(500, { "access-control-allow-origin": pageOrigin });
      return res.end();
    }
    decode(req, res);
  });
  const hooks = fs.readFileSync(path.join(root, "packages/loom_dashboard/priv/static/v1/hooks.js"));
  const pageServer = http.createServer((req, res) => {
    if (req.url === "/hooks.js") {
      res.writeHead(200, { "content-type": "text/javascript" });
      return res.end(hooks);
    }
    res.writeHead(200, { "content-type": "text/html" });
    res.end(page);
  });
  const servers = [codecServer, pageServer];
  codecPort = await listen(codecServer);
  pageOrigin = `http://127.0.0.1:${await listen(pageServer)}`;
  decode = toNodeHandler(createCodecServer({ codec, allowOrigin: pageOrigin }));

  const block = value => JSON.stringify({ result: value, step: "agent" }, null, 2)
    .replace(/&/g, "&amp;").replace(/</g, "&lt;");
  page = `<!doctype html><html><body>
    <div id="loom-dashboard" data-codec-endpoint="http://127.0.0.1:${codecPort}/codec">
      <pre class="loom-json" data-loom-encrypted id="secret"><code>${block(sealed)}</code></pre>
      <pre class="loom-json" id="plain"><code>${block("visible")}</code></pre>
      <p id="settings-codec-status"></p>
    </div>
    <script type="module">
      import { startCodec } from "/hooks.js";
      window.codec = startCodec(document.getElementById("loom-dashboard"));
    </script></body></html>`;

  const browser = await chromium.launch({
    headless: true,
    ...(process.env.CHROMIUM_PATH ? { executablePath: process.env.CHROMIUM_PATH } : {}),
  });
  try {
    const tab = await browser.newPage();
    const errors = [];
    tab.on("pageerror", error => errors.push(error.message));
    await tab.goto(pageOrigin + "/");

    // Decrypted in place, as text: the plaintext's markup is not interpreted.
    await tab.waitForSelector("#secret[data-loom-decrypted]");
    const shown = JSON.parse(await tab.textContent("#secret"));
    assert.deepEqual(shown.result, { ssn: "123-45-6789", note: "<b>not markup</b>" });
    assert.equal(await tab.locator("#secret b").count(), 0);
    assert.equal(await tab.getAttribute("#plain", "data-loom-decrypted"), null);
    assert.equal(decodeRequests, 1);

    // A re-render restores the ciphertext; the cached value is shown again with no request.
    await tab.evaluate(text => {
      const pre = document.getElementById("secret");
      pre.removeAttribute("data-loom-decrypted");
      pre.innerHTML = "<code></code>";
      pre.firstChild.textContent = text;
    }, JSON.stringify({ result: sealed, step: "agent" }, null, 2));
    await tab.waitForSelector("#secret[data-loom-decrypted]");
    assert.equal(decodeRequests, 1);

    // A failing endpoint leaves the value encrypted and says so.
    failing = true;
    const other = await codec.encode({ ssn: "999" });
    await tab.evaluate(text => {
      const pre = document.createElement("pre");
      pre.className = "loom-json";
      pre.id = "later";
      pre.setAttribute("data-loom-encrypted", "");
      pre.textContent = text;
      document.getElementById("loom-dashboard").append(pre);
    }, JSON.stringify({ result: other }));
    await tab.waitForSelector("#later[data-loom-decode-failed]");
    assert.match(await tab.textContent("#settings-codec-status"), /stay as they are/);
    assert.deepEqual(errors, []);
    console.log("Dashboard codec: decrypted in the browser, cached across re-renders, failure flagged");
  } finally {
    await browser.close();
    servers.forEach(server => server.close());
  }
})().catch(error => {
  console.error(error);
  process.exit(1);
});
