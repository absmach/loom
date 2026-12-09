// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// A one-component stand-in for React's useState and useEffect: enough to drive a
// hook outside a renderer. render() calls the hook again with current state.
let slots = [];
let index = 0;
let effects = [];
export function useState(initial) {
  const i = index++;
  if (!(i in slots)) slots[i] = initial;
  return [slots[i], (next) => { slots[i] = typeof next === "function" ? next(slots[i]) : next; }];
}
export function useEffect(effect, deps) {
  const i = index++;
  const previous = effects[i];
  if (!previous || deps.some((d, n) => d !== previous.deps[n])) {
    previous?.cleanup?.();
    effects[i] = { deps, cleanup: effect() };
  }
}
export function render(hook) { index = 0; return hook(); }
export function unmount() { effects.forEach((e) => e?.cleanup?.()); slots = []; effects = []; }
