// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

import { Socket } from "../deps/phoenix/priv/static/phoenix.mjs";
import { LiveSocket } from "../deps/phoenix_live_view/priv/static/phoenix_live_view.esm.js";
import { LoomGraph, LoomActivity, LoomRun, LoomRuns, LoomShell } from "../../../packages/loom_dashboard/assets/hooks.js";
const csrfToken = document
  .querySelector("meta[name='csrf-token']")
  .getAttribute("content");
const liveSocket = new LiveSocket("/live", Socket, {
  params: { _csrf_token: csrfToken },
  hooks: { LoomGraph, LoomActivity, LoomRun, LoomRuns, LoomShell },
});
liveSocket.connect();
window.liveSocket = liveSocket;
