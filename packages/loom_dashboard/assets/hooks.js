// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

export const LoomGraph = {
  mounted() {
    this.run = this.el.dataset.run;
    this.zoom = 1;
    this.x = 0;
    this.y = 0;
    this.fit = () => {
      if (!this.el.clientWidth) return;
      this.fitted = true;
      this.initialized = true;
      this.zoom = Math.min(
        1,
        this.el.clientWidth / Number(this.el.dataset.width),
      );
      this.x = 0;
      this.y = 0;
      this.apply();
    };
    this.apply = () => {
      const view = this.el.querySelector("[data-viewport]");
      if (view)
        view.style.transform = `translate(${this.x}px, ${this.y}px) scale(${this.zoom})`;
      this.el.querySelector("[data-zoom-label]").textContent =
        `${Math.round(this.zoom * 100)}%`;
    };
    this.click = (e) => {
      const button = e.target.closest("[data-zoom]");
      if (!button) return;
      if (button.dataset.zoom === "reset") return this.fit();
      this.fitted = false;
      this.zoom = Math.max(
        0.2,
        Math.min(2, this.zoom * (button.dataset.zoom === "in" ? 1.2 : 1 / 1.2)),
      );
      this.apply();
    };
    this.down = (e) => {
      if (e.button !== 0 || e.target.closest("a,button")) return;
      this.fitted = false;
      this.drag = { x: e.clientX - this.x, y: e.clientY - this.y };
      this.el.setPointerCapture(e.pointerId);
      this.el.classList.add("is-panning");
    };
    this.move = (e) => {
      if (this.drag) {
        this.x = e.clientX - this.drag.x;
        this.y = e.clientY - this.drag.y;
        this.apply();
      }
    };
    this.up = () => {
      this.drag = null;
      this.el.classList.remove("is-panning");
    };
    this.el.addEventListener("click", this.click);
    this.el.addEventListener("pointerdown", this.down);
    this.el.addEventListener("pointermove", this.move);
    this.el.addEventListener("pointerup", this.up);
    this.el.addEventListener("pointercancel", this.up);
    this.resize = new ResizeObserver(() => {
      if (!this.initialized || this.fitted) this.fit();
      else this.apply();
    });
    this.resize.observe(this.el);
    this.fit();
  },
  updated() {
    if (this.run !== this.el.dataset.run) {
      this.run = this.el.dataset.run;
      this.fit();
    } else this.apply();
  },
  destroyed() {
    this.resize.disconnect();
    this.el.removeEventListener("click", this.click);
    this.el.removeEventListener("pointerdown", this.down);
    this.el.removeEventListener("pointermove", this.move);
    this.el.removeEventListener("pointerup", this.up);
    this.el.removeEventListener("pointercancel", this.up);
  },
};

export const LoomActivity = {
  mounted() {
    this.follow();
  },
  updated() {
    this.follow();
  },
  follow() {
    if (this.el.dataset.follow !== "true") return;
    const entries = this.el.querySelector(".loom-activity-entries");
    if (entries) entries.scrollTop = entries.scrollHeight;
  },
};

// Presentation state stays local to this mounted run. No payload or authority is stored.
export const LoomRun = {
  mounted() {
    this.run = this.el.dataset.run;
    this.scroll = new Map();
    this.timingGroups = new Map();
    this.pendingTimingSelection = null;
    this.seen = Number(this.el.dataset.revision);
    this.previousPane = this.el.dataset.pane;
    this.previousStep = this.el.dataset.selectedStep;
    this.previousTab = this.el.dataset.tab;
    this.media = matchMedia("(max-width: 1100px)");
    this.click = (e) => {
      const expand = e.target.closest("[data-timing-expand]");
      if (expand) {
        const open = expand.dataset.timingExpand === "all";
        this.el.querySelectorAll("[data-timing-group]").forEach(group => {
          this.timingGroups.set(group.dataset.timingGroup, open);
          group.open = open;
        });
      }
      const summary = e.target.closest(".loom-timing-summary");
      if (summary && !e.target.closest("a")) {
        e.preventDefault();
        const group = summary.parentElement;
        const selected = summary.getAttribute("aria-current") === "true";
        group.open = !group.open;
        this.timingGroups.set(group.dataset.timingGroup, group.open);
        if (!selected) {
          this.selectTimingImmediately(summary.dataset.timingSelect);
          this.js().patch(summary.dataset.timingSelect);
        }
      }
      const timingLink = e.target.closest(".loom-execution-timeline a[data-phx-link='patch']");
      if (timingLink && !e.ctrlKey && !e.metaKey && !e.shiftKey && !e.altKey && e.button === 0) {
        const url = new URL(timingLink.href);
        if (url.searchParams.has("step")) this.selectTimingImmediately(url.href);
      }
      if (e.target.closest("#run-updates")) {
        this.seen = Number(this.el.dataset.revision);
        this.el.querySelector("#run-updates").hidden = true;
      }
    };
    this.el.addEventListener("click", this.click);
    this.timingNavigationDone = (event) => {
      if (this.pendingTimingSelection && event.detail.to &&
          new URL(event.detail.to, location.href).href === this.pendingTimingSelection.to) {
        this.pendingTimingSelection = null;
        this.syncTimingSelection();
      }
    };
    this.timingNavigationStart = (event) => {
      if (this.pendingTimingSelection && event.detail.to &&
          new URL(event.detail.to, location.href).href !== this.pendingTimingSelection.to) {
        this.pendingTimingSelection = null;
        this.syncTimingSelection();
      }
    };
    window.addEventListener("phx:page-loading-start", this.timingNavigationStart);
    window.addEventListener("phx:page-loading-stop", this.timingNavigationDone);
    // URL fragments do not reach LiveView. Resolve only known legacy fragments
    // through the server's allowlist; an explicit tab always wins.
    this.fragment = location.hash;
    if (this.fragment && !new URL(location.href).searchParams.has("tab"))
      this.pushEvent("reveal_fragment", { fragment: this.fragment });
    else this.revealFragment();
  },
  selectTimingImmediately(path) {
    const url = new URL(path, location.href);
    this.pendingTimingSelection = {
      to: url.href,
      step: url.searchParams.get("step"),
      attempt: url.searchParams.get("attempt"),
      wait: url.searchParams.get("wait"),
      span: url.searchParams.get("span"),
    };
    this.syncTimingSelection();
  },
  syncTimingSelection() {
    const selection = this.pendingTimingSelection || {
      step: this.el.dataset.selectedStep,
      attempt: this.el.dataset.selectedAttempt,
      wait: this.el.dataset.selectedWait,
      span: this.el.dataset.selectedSpan,
    };
    this.el.querySelectorAll(".loom-timing-grid [data-timing-step]").forEach(node => {
      const selected = node.dataset.timingStep === selection.step &&
        (selection.span ? node.dataset.timingSpan === selection.span
          : selection.wait ? node.dataset.timingWait === selection.wait
          : selection.attempt ? node.dataset.timingAttempt === selection.attempt && !node.dataset.timingSpan
            : node.matches("summary"));
      if (selected) node.setAttribute("aria-current", "true");
      else node.removeAttribute("aria-current");
    });
  },
  disconnected() {
    this.pendingTimingSelection = null;
    this.syncTimingSelection();
  },
  scrollKey(el) {
    return `${this.el.dataset.selectedStep}:${this.el.dataset.selectedAttempt}:${el.dataset.scroll}`;
  },
  beforeUpdate() {
    this.el.querySelectorAll("[data-scroll]").forEach((el) => {
      if (el.getClientRects().length)
        this.scroll.set(this.scrollKey(el), el.scrollTop);
    });
  },
  updated() {
    if (this.run !== this.el.dataset.run) {
      this.run = this.el.dataset.run;
      this.scroll.clear();
      this.timingGroups.clear();
      this.pendingTimingSelection = null;
      this.seen = Number(this.el.dataset.revision);
    }
    this.syncTimingSelection();
    this.el.querySelectorAll("[data-timing-group]").forEach(group => {
      if (this.timingGroups.has(group.dataset.timingGroup))
        group.open = this.timingGroups.get(group.dataset.timingGroup);
    });
    this.el.querySelectorAll("[data-scroll]").forEach((el) => {
      if (el.getClientRects().length)
        el.scrollTop = this.scroll.get(this.scrollKey(el)) || 0;
    });
    this.el.querySelector("#run-updates").hidden =
      Number(this.el.dataset.revision) <= this.seen;
    if (
      this.media.matches &&
      this.el.dataset.tab === "execution" &&
      (this.previousPane !== this.el.dataset.pane ||
        this.previousStep !== this.el.dataset.selectedStep ||
        this.previousTab !== "execution")
    ) {
      const active = document.activeElement;
      requestAnimationFrame(() => {
        // A navigation patch must not steal focus from an interaction that
        // happened while it was arriving (for example opening a disclosure).
        const current = document.activeElement;
        if (
          (current !== active && current !== document.body) ||
          (current?.closest("#step-inspector") &&
            current.id !== "back-to-graph")
        )
          return;
        const timelineTarget = [...this.el.querySelectorAll("[data-timing-step]")].find(
          (node) => node.dataset.timingStep === this.el.dataset.selectedStep &&
            (this.el.dataset.selectedSpan
              ? node.dataset.timingSpan === this.el.dataset.selectedSpan
              : this.el.dataset.selectedWait
              ? node.dataset.timingWait === this.el.dataset.selectedWait
              : this.el.dataset.selectedAttempt
                ? node.dataset.timingAttempt === this.el.dataset.selectedAttempt && !node.dataset.timingSpan
                : true));
        const target =
          this.el.dataset.pane === "inspector"
            ? this.el.querySelector("#step-inspector-title")
            : this.el.dataset.executionView === "timeline"
              ? timelineTarget || this.el.querySelector("#execution-view-timeline")
              : [...this.el.querySelectorAll("[data-step].loom-node")].find(
                (node) => node.dataset.step === this.el.dataset.selectedStep,
              );
        const timingGroup = target?.closest("[data-timing-group]");
        if (timingGroup && !target.matches("summary")) {
          timingGroup.open = true;
          this.timingGroups.set(timingGroup.dataset.timingGroup, true);
        }
        target?.focus({ preventScroll: true });
        target?.scrollIntoView({ block: "nearest" });
      });
    }
    this.previousPane = this.el.dataset.pane;
    this.previousStep = this.el.dataset.selectedStep;
    this.previousTab = this.el.dataset.tab;
    this.revealFragment();
  },
  revealFragment() {
    const fragment = this.fragment || location.hash;
    if (!fragment || this.revealed === fragment) return;
    let target;
    try {
      target = document.getElementById(decodeURIComponent(fragment.slice(1)));
    } catch {
      return;
    }
    if (!target || target.closest("[hidden]")) return;
    for (
      let parent = target;
      parent && parent !== this.el;
      parent = parent.parentElement
    )
      if (parent.tagName === "DETAILS") parent.open = true;
    requestAnimationFrame(() => target.scrollIntoView({ block: "nearest" }));
    this.revealed = fragment;
    this.fragment = null;
  },
  destroyed() {
    this.el.removeEventListener("click", this.click);
    window.removeEventListener("phx:page-loading-start", this.timingNavigationStart);
    window.removeEventListener("phx:page-loading-stop", this.timingNavigationDone);
  },
};

// Saved views contain only bounded presentation/query values. Applying a view
// always goes through the server's current workspace and authorization checks.
export const LoomRuns = {
  mounted() {
    this.click = (event) => {
      const id = event.target.closest("button")?.id;
      if (!["save-run-view", "apply-run-view", "delete-run-view", "copy-run-view"].includes(id)) return;
      event.preventDefault();
      this.act(id);
    };
    this.el.addEventListener("click", this.click);
    this.syncScope();
  },
  updated() { this.syncScope(); },
  destroyed() { this.el.removeEventListener("click", this.click); },
  field(id) { return this.el.querySelector(`#${id}`); },
  notice(message) { this.field("run-view-notice").textContent = message; },
  config(value) {
    const clean = {};
    if (!value || typeof value !== "object" || Array.isArray(value)) return clean;
    for (const key of ["view", "q", "status", "from", "to", "columns"]) {
      if (typeof value[key] === "string" && value[key].length <= (key === "q" ? 256 : 128)) clean[key] = value[key];
    }
    return clean;
  },
  syncScope() {
    if (this.scope === this.el.dataset.scope) return;
    this.scope = this.el.dataset.scope;
    this.key = `loom:runs:v1:${location.origin}:${this.el.dataset.base}:${this.scope}`;
    this.views = [];
    this.field("run-view-name").value = "";
    this.field("run-view-link").value = "";
    this.field("run-view-link").hidden = true;
    this.notice("");
    try {
      const raw = localStorage.getItem(this.key);
      if (raw && raw.length > 20000) throw new Error("oversized");
      const data = raw ? JSON.parse(raw) : [];
      if (!Array.isArray(data)) throw new Error("invalid");
      this.views = data.slice(0, 10).filter((view) => view && typeof view.name === "string" && view.name.trim() && view.name.length <= 64 && view.params && typeof view.params === "object" && !Array.isArray(view.params))
        .map((view) => ({name: view.name, params: this.config(view.params)}));
    } catch (_) { this.notice("Saved views could not be loaded in this browser."); }
    this.renderViews();
  },
  renderViews(selected = "") {
    const select = this.field("saved-run-view");
    select.replaceChildren(new Option("Choose a saved view", ""));
    this.views.forEach((view, index) => select.add(new Option(view.name, String(index))));
    select.value = selected;
  },
  persist(next, selected) {
    try {
      localStorage.setItem(this.key, JSON.stringify(next));
      this.views = next;
      this.renderViews(selected);
      return true;
    } catch (_) {
      this.notice("This browser could not save the view. You can still copy its link.");
      return false;
    }
  },
  async act(id) {
    this.syncScope();
    if (!this.scope) return;
    const scope = this.scope;
    if (id === "copy-run-view") {
      const url = new URL(this.el.dataset.viewUrl, location.origin);
      if (url.origin !== location.origin) return;
      try {
        await navigator.clipboard.writeText(url.href);
        if (this.scope === scope) this.notice("View link copied.");
      } catch (_) {
        if (this.scope !== scope) return;
        const input = this.field("run-view-link");
        input.value = url.href;
        input.hidden = false;
        input.focus();
        input.select();
        this.notice("Copy this view link.");
      }
      return;
    }
    if (id === "save-run-view") {
      const name = this.field("run-view-name").value.trim().slice(0, 64);
      if (!name) return this.notice("Enter a name for this view.");
      const next = [...this.views];
      const existing = next.findIndex((view) => view.name === name);
      if (existing < 0 && next.length >= 10) return this.notice("You can save 10 views. Delete one or reuse its name.");
      const view = {name, params: this.config(JSON.parse(this.el.dataset.viewConfig))};
      const index = existing < 0 ? next.length : existing;
      next[index] = view;
      if (this.persist(next, String(index))) this.notice(existing < 0 ? "View saved." : "View updated.");
      return;
    }
    const selected = this.field("saved-run-view").value;
    if (selected === "" || !this.views[Number(selected)]) return this.notice("Choose a saved view first.");
    if (id === "apply-run-view") {
      this.pushEvent("apply_run_view", {scope, params: this.config(this.views[Number(selected)].params)});
      this.notice("View applied.");
    } else if (this.persist(this.views.filter((_, index) => index !== Number(selected)), "")) {
      this.notice("View deleted.");
    }
  },
};

// Shell preferences stay local to this dashboard; never modify the host document.
// Live navigation remounts the shell; retain its menu position for this page session.
const sidebarScrollPositions = new Map();

// Encrypted and offloaded payloads: JSON blocks the server marks
// data-loom-encrypted contain {"loom:encrypted": ...} values or references to
// large payloads kept in the host's storage ({"loom:offloaded": ...}). The
// browser sends just those values to the
// codec endpoint (the host's, or one set in Settings and kept in this browser),
// which holds the keys, and shows the decoded JSON in place. Loom never sees keys
// or plaintext. Decoded values are cached for the page, so LiveView re-renders do
// not ask again.
const SEALED = ["loom:encrypted", "loom:offloaded"];
const sealedValue = v => v !== null && typeof v === "object" && !Array.isArray(v) &&
  Object.keys(v).length === 1 && SEALED.some(mark => v[mark] !== null && typeof v[mark] === "object");
const sealedValues = (v, out = []) => {
  if (sealedValue(v)) out.push(v);
  else if (Array.isArray(v)) v.forEach(x => sealedValues(x, out));
  else if (v !== null && typeof v === "object") Object.values(v).forEach(x => sealedValues(x, out));
  return out;
};
const unsealed = (v, cache) => {
  if (sealedValue(v)) return cache.get(JSON.stringify(v));
  if (Array.isArray(v)) return v.map(x => unsealed(x, cache));
  if (v !== null && typeof v === "object") return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, unsealed(x, cache)]));
  return v;
};
const codecUrlAllowed = value => {
  try {
    const url = new URL(value);
    return url.protocol === "https:" || (url.protocol === "http:" && ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname));
  } catch (_) { return false; }
};

export function startCodec(root) {
  const cache = new Map();
  let failedUntil = 0, timer = null, stopped = false;
  const local = () => { try { return localStorage.getItem("loom:codec:endpoint") || ""; } catch (_) { return ""; } };
  const endpoint = () => (local() || root.dataset.codecEndpoint || "").replace(/\/+$/, "");
  const status = text => { const el = root.querySelector("#settings-codec-status"); if (el) el.textContent = text; };
  const observer = new MutationObserver(() => schedule());
  const observe = () => { if (!stopped) observer.observe(root, {childList: true, subtree: true, characterData: true}); };
  const schedule = () => { clearTimeout(timer); timer = setTimeout(scan, 50); };

  async function scan() {
    const input = root.querySelector("[data-codec-setting]");
    if (input && document.activeElement !== input) input.value = local();
    const url = endpoint();
    if (!url || stopped) return;
    const blocks = [...root.querySelectorAll("pre.loom-json[data-loom-encrypted]:not([data-loom-decrypted])")]
      .map(pre => { try { return [pre, JSON.parse(pre.textContent)]; } catch (_) { return null; } })
      .filter(Boolean);
    if (!blocks.length) return;
    const missing = new Map();
    blocks.forEach(([, value]) => sealedValues(value).forEach(v => {
      const key = JSON.stringify(v);
      if (!cache.has(key)) missing.set(key, v);
    }));
    let failure = null;
    if (missing.size && Date.now() < failedUntil) failure = "the codec endpoint failed recently";
    const keys = [...missing.keys()];
    for (let i = 0; i < keys.length && !failure; i += 64) {
      const chunk = keys.slice(i, i + 64);
      try {
        const response = await fetch(url + "/decode", {
          method: "POST", headers: {"content-type": "application/json"},
          credentials: root.dataset.codecCredentials === "include" ? "include" : "omit",
          body: JSON.stringify({values: chunk.map(k => missing.get(k))}),
        });
        if (!response.ok) throw new Error(`the codec endpoint answered ${response.status}`);
        const {values} = await response.json();
        if (!Array.isArray(values) || values.length !== chunk.length) throw new Error("the codec endpoint answered an unexpected shape");
        chunk.forEach((k, j) => cache.set(k, values[j]));
      } catch (error) {
        failedUntil = Date.now() + 30000;
        failure = error.message || "the codec endpoint could not be reached";
      }
    }
    status(failure ? `Encrypted or offloaded payloads stay as they are: ${failure}.` : "");
    observer.disconnect();
    for (const [pre, value] of blocks) {
      if (!pre.isConnected) continue;
      const found = sealedValues(value);
      if (found.every(v => cache.has(JSON.stringify(v)))) {
        const code = document.createElement("code");
        code.textContent = JSON.stringify(unsealed(value, cache), null, 2);
        pre.replaceChildren(code);
        pre.dataset.loomDecrypted = "true";
        pre.title = "Decrypted in this browser by your codec endpoint";
        delete pre.dataset.loomDecodeFailed;
      } else if (failure) {
        pre.dataset.loomDecodeFailed = "true";
        pre.title = `Not decrypted: ${failure}`;
      }
    }
    observe();
  }

  const onChange = event => {
    if (!event.target.matches("[data-codec-setting]")) return;
    const value = event.target.value.trim();
    if (value && !codecUrlAllowed(value)) {
      status("Use an https endpoint (or http on localhost).");
      return;
    }
    try {
      if (value) localStorage.setItem("loom:codec:endpoint", value); else localStorage.removeItem("loom:codec:endpoint");
      status(value ? "Codec endpoint saved in this browser." : "Using the host's codec endpoint, if any.");
    } catch (_) {
      status("Browser storage is unavailable.");
    }
    cache.clear();
    failedUntil = 0;
    schedule();
  };
  root.addEventListener("change", onChange);
  observe();
  schedule();
  return {
    stop() {
      stopped = true;
      observer.disconnect();
      clearTimeout(timer);
      root.removeEventListener("change", onChange);
    },
  };
}

export const LoomShell = {
  mounted() {
    this.sidebarScroll = this.el.querySelector(".loom-sidebar-scroll");
    this.sidebarScrollKey = this.el.querySelector("#overview-nav").pathname;
    this.rememberSidebarScroll = () => {
      if (this.el.isConnected) sidebarScrollPositions.set(this.sidebarScrollKey, this.sidebarScroll.scrollTop);
    };
    this.sidebarScroll.addEventListener("scroll", this.rememberSidebarScroll, {passive: true});
    this.command = this.el.querySelector("#loom-command");
    this.commandQuery = this.command.querySelector("input");
    this.searchPages = () => {
      const term = this.commandQuery.value.trim().toLocaleLowerCase();
      const source = [...this.el.querySelectorAll(".loom-sidebar nav a[href]")];
      const signature = JSON.stringify([term, source.map(link => [link.href, link.textContent])]);
      if (signature === this.commandSignature) return;
      this.commandSignature = signature;
      const results = this.command.querySelector("[data-command-results]");
      results.replaceChildren();
      source.forEach(link => {
        if (!link.textContent.toLocaleLowerCase().includes(term)) return;
        const copy = link.cloneNode(true);
        copy.removeAttribute("id");
        copy.removeAttribute("aria-current");
        copy.className = "loom-command-result";
        results.append(copy);
      });
      this.command.querySelector("[data-command-empty]").hidden = results.children.length > 0;
    };
    this.openCommand = () => {
      if (this.open) this.close();
      this.commandQuery.value = "";
      this.searchPages();
      if (!this.command.open) this.command.showModal();
      this.commandQuery.focus();
    };
    this.commandInput = () => this.searchPages();
    this.commandQuery.addEventListener("input", this.commandInput);
    this.commandKey = event => {
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "k") {
        event.preventDefault();
        if (this.command.open) this.command.close(); else this.openCommand();
      }
      if (!this.command.open) return;
      if (event.key === "Escape") {
        event.preventDefault(); this.command.close(); return;
      }
      if (["ArrowDown", "ArrowUp"].includes(event.key)) {
        const links = [...this.command.querySelectorAll("a")];
        if (!links.length) return;
        event.preventDefault();
        const next = links.indexOf(document.activeElement) + (event.key === "ArrowDown" ? 1 : -1);
        links[(next + links.length) % links.length].focus();
      }
      if (event.key === "Enter" && document.activeElement === this.commandQuery) {
        event.preventDefault(); this.command.querySelector("a")?.click();
      }
    };
    document.addEventListener("keydown", this.commandKey);
    this.mobile = window.matchMedia("(max-width: 760px)");
    this.collapsed = false;
    this.open = false;
    this.theme = "dark";
    this.sidebarWidth = 226;
    this.widthLimit = () => Math.max(226, Math.min(420, Math.floor(this.el.clientWidth * .45)));
    this.syncWidth = () => {
      const width = Math.max(226, Math.min(this.sidebarWidth, this.widthLimit()));
      this.el.style.setProperty("--loom-sidebar-expanded-width", `${width}px`);
      const handle = this.el.querySelector("[data-sidebar-resize]");
      handle.setAttribute("aria-valuenow", String(width));
      handle.setAttribute("aria-valuemax", String(this.widthLimit()));
    };
    this.saveWidth = () => {
      try { localStorage.setItem("loom:sidebar:width", String(this.sidebarWidth)); } catch (_) {}
    };
    try { if (localStorage.getItem("loom:theme") === "light") this.theme = "light"; } catch (_) {}
    try { this.collapsed = localStorage.getItem("loom:sidebar:collapsed") === "true"; } catch (_) {}
    try {
      const width = Number(localStorage.getItem("loom:sidebar:width"));
      if (Number.isFinite(width) && width >= 226) this.sidebarWidth = Math.min(420, width);
    } catch (_) {}
    this.sync = () => {
      this.syncWidth();
      this.el.dataset.theme = this.theme;
      const themeToggle = this.el.querySelector("[data-theme-toggle]");
      const themeLabel = this.theme === "dark" ? "Switch to light theme" : "Switch to dark theme";
      themeToggle.setAttribute("aria-label", themeLabel);
      themeToggle.setAttribute("title", themeLabel);
      this.el.dataset.sidebarCollapsed = String(this.collapsed);
      this.el.dataset.navOpen = String(this.open);
      const toggle = this.el.querySelector("[data-sidebar-toggle]");
      const label = this.mobile.matches ? "Close navigation" : this.collapsed ? "Expand navigation" : "Collapse navigation";
      toggle.setAttribute("aria-label", label);
      toggle.setAttribute("title", label);
      toggle.setAttribute("aria-expanded", String(this.mobile.matches ? this.open : !this.collapsed));
      this.el.querySelector("[data-sidebar-open]").setAttribute("aria-expanded", String(this.open));
      this.el.querySelector(".loom-main").inert = this.mobile.matches && this.open;
      this.el.querySelector(".loom-sidebar").inert = this.mobile.matches && !this.open;
      const themePreference = this.el.querySelector('[data-shell-preference="theme"]');
      if (themePreference) themePreference.value = this.theme;
      const sidebarPreference = this.el.querySelector('[data-shell-preference="sidebar"]');
      if (sidebarPreference) sidebarPreference.value = this.collapsed ? "collapsed" : "expanded";
      const preferenceStatus = this.el.querySelector("#settings-preference-status");
      if (preferenceStatus) preferenceStatus.textContent = this.preferenceNotice || "";
    };
    this.close = (restore = false) => {
      this.open = false;
      this.sync();
      if (restore) this.el.querySelector("[data-sidebar-open]").focus();
    };
    this.onClick = (event) => {
      if (event.target.closest(".loom-sidebar a")) this.rememberSidebarScroll();
      if (event.target.closest("[data-command-open]")) {
        this.openCommand();
      } else if (event.target.closest("[data-command-close], .loom-command a") || event.target === this.command) {
        this.command.close();
      } else if (event.target.closest("[data-theme-toggle]")) {
        this.theme = this.theme === "dark" ? "light" : "dark";
        try { localStorage.setItem("loom:theme", this.theme); } catch (_) {}
        this.sync();
      } else if (event.target.closest("[data-sidebar-open]")) {
        this.open = true;
        this.sync();
        this.el.querySelector("[data-sidebar-toggle]").focus();
      } else if (event.target.closest("[data-sidebar-close]")) {
        this.close(true);
      } else if (event.target.closest("[data-sidebar-toggle]")) {
        if (this.mobile.matches) return this.close(true);
        this.collapsed = !this.collapsed;
        try { localStorage.setItem("loom:sidebar:collapsed", String(this.collapsed)); } catch (_) {}
        this.sync();
      } else if (event.target.closest(".loom-sidebar a") && this.mobile.matches) {
        this.close(true);
      }
    };
    this.onKey = (event) => {
      if (event.target.closest("[data-sidebar-resize]") && !this.mobile.matches && !this.collapsed) {
        const width = parseInt(this.el.style.getPropertyValue("--loom-sidebar-expanded-width"), 10);
        const step = event.shiftKey ? 40 : 10;
        const widths = {ArrowLeft: width - step, ArrowRight: width + step, Home: 226, End: this.widthLimit(), Enter: 226};
        if (Object.hasOwn(widths, event.key)) {
          event.preventDefault();
          this.sidebarWidth = Math.max(226, Math.min(widths[event.key], this.widthLimit()));
          this.syncWidth();
          this.saveWidth();
        }
      }
      if (!this.mobile.matches || !this.open) return;
      if (event.key === "Escape") { event.preventDefault(); this.close(true); }
      if (event.key === "Tab") {
        const focusable = [...this.el.querySelectorAll('.loom-sidebar a[href], .loom-sidebar button, .loom-sidebar select')].filter(el => el.getClientRects().length && !el.disabled);
        const first = focusable[0], last = focusable.at(-1);
        if (event.shiftKey && document.activeElement === first) { event.preventDefault(); last.focus(); }
        else if (!event.shiftKey && document.activeElement === last) { event.preventDefault(); first.focus(); }
      }
    };
    this.endDrag = () => {
      if (!this.drag) return;
      const {handle, pointerId} = this.drag;
      this.drag = null;
      if (handle.hasPointerCapture(pointerId)) handle.releasePointerCapture(pointerId);
      delete this.el.dataset.sidebarResizing;
      this.saveWidth();
    };
    this.onPointerDown = (event) => {
      const handle = event.target.closest("[data-sidebar-resize]");
      if (!handle || event.button !== 0 || this.mobile.matches || this.collapsed || this.drag) return;
      event.preventDefault();
      handle.focus();
      this.drag = {handle, pointerId: event.pointerId, startX: event.clientX, width: this.el.querySelector(".loom-sidebar").getBoundingClientRect().width};
      handle.setPointerCapture(event.pointerId);
      this.el.dataset.sidebarResizing = "true";
    };
    this.onPointerMove = (event) => {
      if (!this.drag || this.drag.pointerId !== event.pointerId) return;
      this.sidebarWidth = Math.round(Math.max(226, Math.min(this.drag.width + event.clientX - this.drag.startX, this.widthLimit())));
      this.syncWidth();
    };
    this.onPointerEnd = (event) => {
      if (this.drag?.pointerId === event.pointerId) this.endDrag();
    };
    this.onDoubleClick = (event) => {
      if (!event.target.closest("[data-sidebar-resize]") || this.mobile.matches || this.collapsed) return;
      this.sidebarWidth = 226;
      this.syncWidth();
      this.saveWidth();
    };
    this.onResize = () => { this.endDrag(); this.close(); };
    this.onWorkspaceChange = event => {
      if (event.target.id === "workspace-select" && this.mobile.matches) this.close(true);
      const preference = event.target.dataset.shellPreference;
      const value = event.target.value;
      let key;
      if (preference === "theme" && ["dark", "light"].includes(value)) {
        this.theme = value;
        key = "loom:theme";
      } else if (preference === "sidebar" && ["expanded", "collapsed"].includes(value)) {
        this.collapsed = value === "collapsed";
        key = "loom:sidebar:collapsed";
      } else {
        return;
      }
      try {
        localStorage.setItem(key, preference === "theme" ? this.theme : String(this.collapsed));
        this.preferenceNotice = "Preference saved in this browser.";
      } catch (_) {
        this.preferenceNotice = "Preference applied for this page. Browser storage is unavailable.";
      }
      this.sync();
    };
    this.el.addEventListener("change", this.onWorkspaceChange);
    this.el.addEventListener("click", this.onClick);
    this.el.addEventListener("keydown", this.onKey);
    this.el.addEventListener("pointerdown", this.onPointerDown);
    this.el.addEventListener("pointermove", this.onPointerMove);
    this.el.addEventListener("pointerup", this.onPointerEnd);
    this.el.addEventListener("pointercancel", this.onPointerEnd);
    this.el.addEventListener("lostpointercapture", this.onPointerEnd);
    this.el.addEventListener("dblclick", this.onDoubleClick);
    window.addEventListener("resize", this.syncWidth);
    window.addEventListener("blur", this.endDrag);
    this.mobile.addEventListener("change", this.onResize);
    this.sync();
    this.sidebarScroll.scrollTop = sidebarScrollPositions.get(this.sidebarScrollKey) || 0;
    this.codec = startCodec(this.el);
  },
  updated() { this.sync(); if (this.command.open) this.searchPages(); },
  destroyed() {
    this.codec?.stop();
    this.sidebarScroll.removeEventListener("scroll", this.rememberSidebarScroll);
    document.removeEventListener("keydown", this.commandKey);
    this.el.removeEventListener("change", this.onWorkspaceChange);
    this.commandQuery.removeEventListener("input", this.commandInput);
    this.command.close();
    this.endDrag();
    this.el.removeEventListener("click", this.onClick);
    this.el.removeEventListener("keydown", this.onKey);
    this.el.removeEventListener("pointerdown", this.onPointerDown);
    this.el.removeEventListener("pointermove", this.onPointerMove);
    this.el.removeEventListener("pointerup", this.onPointerEnd);
    this.el.removeEventListener("pointercancel", this.onPointerEnd);
    this.el.removeEventListener("lostpointercapture", this.onPointerEnd);
    this.el.removeEventListener("dblclick", this.onDoubleClick);
    window.removeEventListener("resize", this.syncWidth);
    window.removeEventListener("blur", this.endDrag);
    this.mobile.removeEventListener("change", this.onResize);
  },
};
