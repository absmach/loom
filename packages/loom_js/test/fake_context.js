// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// An in-memory journal with Loom's step semantics, for adapter tests without a
// server: a completed key returns its record, a changed input is a divergence,
// and an error inside the step leaves the entry open.
export class Journal {
  entries = new Map();
}

function paused(key) {
  const error = new Error(`step paused at ${key}`);
  error.name = "Yield";
  return error;
}

export class FakeContext {
  constructor(journal) {
    this.journal = journal;
    this.signal = new AbortController().signal;
    this.calls = [];
    this.taken = [];
  }
  // Rate-limit grants and settlements are journal entries too: recorded once.
  async rateLimit(key, limiter, { units = 1, limitKey } = {}) {
    const entry = this.journal.entries.get(key);
    if (entry) return entry.result;
    this.taken.push({ key, limiter, units, limitKey });
    const result = { units, remaining: 100 - units };
    this.journal.entries.set(key, { state: "completed", result });
    return result;
  }
  async settleRateLimit(acquiredKey, used) {
    const key = `${acquiredKey}:settle`;
    const entry = this.journal.entries.get(key);
    if (entry) return entry.result;
    this.taken.push({ key, settled: used });
    const result = { delta: used - this.journal.entries.get(acquiredKey).result.units };
    this.journal.entries.set(key, { state: "completed", result });
    return result;
  }
  // A question is answered from `answers` (by key) once; until then the step
  // pauses, as Loom's ask does, with a Yield-like error.
  async ask(key, question, { answerSchema, timeoutMs } = {}) {
    const entry = this.journal.entries.get(key);
    if (entry) return entry.result;
    this.asked = [...(this.asked ?? []), { key, question, answerSchema, timeoutMs }];
    const answers = this.journal.answers ?? {};
    if (!(key in answers)) {
      // Like Loom's context, remember the pause: later journal calls refuse.
      this.yielded = key;
      throw paused(key);
    }
    const result = answers[key] === "timeout" ? { answered: false, answer: null } : { answered: true, answer: answers[key] };
    this.journal.entries.set(key, { state: "completed", result });
    return result;
  }
  async step(key, effect, fn, { input, cache } = {}) {
    if (this.yielded) throw paused(this.yielded);
    this.calls.push({ key, effect, input, ...(cache ? { cache } : {}) });
    const entry = this.journal.entries.get(key);
    if (entry?.state === "completed") {
      if (JSON.stringify(entry.input) !== JSON.stringify(input ?? null)) throw new Error("journal_divergence");
      return entry.result;
    }
    this.journal.entries.set(key, { effect, input: input ?? null, state: "open" });
    const result = JSON.parse(JSON.stringify(await fn()));
    this.journal.entries.set(key, { effect, input: input ?? null, state: "completed", result });
    return result;
  }
}
