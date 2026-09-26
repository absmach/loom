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
