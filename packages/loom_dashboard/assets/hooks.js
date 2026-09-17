export const LoomGraph = {
  mounted() {
    this.zoom = 1;
    this.x = 0;
    this.y = 0;
    this.fit = () => {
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
      this.zoom = Math.max(
        0.2,
        Math.min(2, this.zoom * (button.dataset.zoom === "in" ? 1.2 : 1 / 1.2)),
      );
      this.apply();
    };
    this.down = (e) => {
      if (e.button !== 0 || e.target.closest("a,button")) return;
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
    this.resize = new ResizeObserver(() => this.fit());
    this.resize.observe(this.el);
    this.fit();
  },
  updated() {
    this.apply();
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
  mounted() { this.follow(); },
  updated() { this.follow(); },
  follow() {
    if (this.el.dataset.follow !== "true") return;
    const entries = this.el.querySelector(".loom-activity-entries");
    if (entries) entries.scrollTop = entries.scrollHeight;
  },
};
