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
    this.seen = Number(this.el.dataset.revision);
    this.previousPane = this.el.dataset.pane;
    this.previousStep = this.el.dataset.selectedStep;
    this.previousTab = this.el.dataset.tab;
    this.media = matchMedia("(max-width: 1100px)");
    this.click = (e) => {
      if (e.target.closest("#run-updates")) {
        this.seen = Number(this.el.dataset.revision);
        this.el.querySelector("#run-updates").hidden = true;
      }
    };
    this.el.addEventListener("click", this.click);
    // URL fragments do not reach LiveView. Resolve only known legacy fragments
    // through the server's allowlist; an explicit tab always wins.
    this.fragment = location.hash;
    if (this.fragment && !new URL(location.href).searchParams.has("tab"))
      this.pushEvent("reveal_fragment", { fragment: this.fragment });
    else this.revealFragment();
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
      this.seen = Number(this.el.dataset.revision);
    }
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
        const target =
          this.el.dataset.pane === "inspector"
            ? this.el.querySelector("#step-inspector-title")
            : [...this.el.querySelectorAll("[data-step].loom-node")].find(
                (node) => node.dataset.step === this.el.dataset.selectedStep,
              );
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
  },
};
