// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Connects the dashboard's live pages. Phoenix and LiveView are loaded before this
// module, from the server's own dependencies.
import {
  LoomGraph,
  LoomActivity,
  LoomRun,
  LoomRuns,
  LoomShell,
} from "/loom-assets/v1/hooks.js";

const csrfToken = document
  .querySelector("meta[name='csrf-token']")
  .getAttribute("content");
const liveSocket = new window.LiveView.LiveSocket("/live", window.Phoenix.Socket, {
  params: { _csrf_token: csrfToken },
  hooks: { LoomGraph, LoomActivity, LoomRun, LoomRuns, LoomShell },
});
liveSocket.connect();

// The server's own pages use the theme chosen in the dashboard.
const page = document.querySelector("[data-service-page]");
if (page) {
  try {
    if (localStorage.getItem("loom:theme") === "light") page.dataset.theme = "light";
  } catch (_) {}
}
