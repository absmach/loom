# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Journal and completion semantics against a fake transport (no server needed)."""

import email.utils
import json
import logging
import os
import sys
import time
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "src"))

from loom_worker import Context, Failed, Hooks, StepError, StepFailure, Worker, Yield, run_handler  # noqa: E402


class FakeClient:
    def __init__(self, replies):
        self.replies = list(replies)
        self.calls = []

    def post(self, path, body):
        self.calls.append((path, body))
        return self.replies.pop(0) if self.replies else {}


IDENTITY = {"workflow_id": "w", "attempt_id": "a", "claim_id": "c"}


class RecordedResultTest(unittest.TestCase):
    """The first run returns a call's result as Loom recorded it, as a replay will."""

    def test_the_first_run_sees_what_a_replay_will(self):
        # Loom sends back what it recorded: keys in its order, tuples as lists.
        echo = json.loads(json.dumps({"a": [1, 2], "b": 1}))
        client = FakeClient([{"state": "new"}, {"state": "completed", "result": echo}])
        first = Context(client, IDENTITY, {}).step("plan", "read_only", lambda: {"b": 1, "a": (1, 2)})
        replayed = Context(FakeClient([{"state": "completed", "result": echo}]), IDENTITY, {}).step(
            "plan", "read_only", lambda: self.fail("ran again"))
        self.assertEqual(json.dumps(first), json.dumps(replayed))
        failing = FakeClient([{"state": "new"}, {"state": "failed", "result": {"code": [1]}}])
        with self.assertRaises(StepError) as raised:
            Context(failing, IDENTITY, {}).step("f", "read_only", lambda: (_ for _ in ()).throw(StepFailure({"code": (1,)})))
        self.assertEqual(raised.exception.result, {"code": [1]})
        # A server before 0.5 sends no result back: the value given is returned.
        old = FakeClient([{"state": "new"}, {"state": "completed"}])
        self.assertEqual(Context(old, IDENTITY, {}).step("p", "read_only", lambda: {"b": 1}), {"b": 1})

    def test_an_offloaded_result_is_not_fetched_again(self):
        from loom_worker import OffloadingCodec
        gets = []

        class Store:
            blobs = {}

            def put(self, key, data):
                self.blobs[key] = data

            def get(self, key):
                gets.append(key)
                return self.blobs[key]

        class Echo(FakeClient):
            def post(self, path, body):
                self.calls.append((path, body))
                return {"state": "new"} if path.endswith("begin") else {"state": "completed", "result": body["result"]}

        client = Echo([])
        ctx = Context(client, IDENTITY, {}, codec=OffloadingCodec(Store(), threshold_bytes=256))
        big = {"text": "x" * 1000}
        self.assertEqual(ctx.step("big", "read_only", lambda: big), big)
        self.assertIn("loom:offloaded", client.calls[1][1]["result"])
        self.assertEqual(gets, [])


class RestartTest(unittest.TestCase):
    """Loom goes away while a call runs. Every request answers as if it were down."""

    def attempt(self, down_s, lease_ms):
        from loom_worker import LoomError, TransportError
        test, self.calls, self.beats, self.completed, self.cancelled = self, 0, [], [], None

        class Restarting:
            back = None
            failed = 0

            def post(self, path, body, timeout=None):
                if self.back and time.monotonic() < self.back:
                    self.failed += 1
                    raise LoomError(503, "unavailable") if self.failed % 2 else TransportError("down")
                if path.endswith("claim"):
                    return {"envelope": {"operation": "op", "operation_version": "1"}, "lease_ms": lease_ms}
                if path.endswith("heartbeat"):
                    test.beats.append(body["sequence"])
                    return {"lease_ms": lease_ms}
                if path.endswith("journal_begin"):
                    return {"state": "new", "idempotency_key": "k"}
                if path.endswith("complete"):
                    test.completed.append(body)
                return {"state": "completed"}

        client = Restarting()

        def handler(ctx):
            def pay():
                self.calls += 1
                client.back = time.monotonic() + down_s
                return {"paid": True}
            try:
                return ctx.step("pay", "billable", pay)
            finally:
                self.cancelled = ctx.cancelled.is_set()

        Worker(client, {("op", "1"): handler}, heartbeat_s=0.3).handle({"workflow_id": "w", "attempt_id": "a"})

    def test_a_call_is_recorded_when_loom_comes_back_within_the_lease(self):
        self.attempt(down_s=1.0, lease_ms=3000)
        self.assertEqual((self.calls, self.cancelled), (1, False))
        self.assertEqual([c["output"] for c in self.completed], [{"paid": True}])
        self.assertEqual(self.beats, sorted(set(self.beats)))

    def test_a_worker_gives_up_once_its_lease_has_passed(self):
        from loom_worker import LoomError, TransportError
        began = time.monotonic()
        logging.disable(logging.CRITICAL)
        try:
            with self.assertRaises((LoomError, TransportError)):
                self.attempt(down_s=30, lease_ms=800)
        finally:
            logging.disable(logging.NOTSET)
        self.assertLess(time.monotonic() - began, 3)
        self.assertEqual(self.completed, [])


class ContextTest(unittest.TestCase):
    def test_recorded_step_is_reused_without_running(self):
        ctx = Context(FakeClient([{"state": "completed", "result": {"x": 1}}]), IDENTITY, {})
        self.assertEqual(ctx.step("plan", "billable", lambda: self.fail("ran again")), {"x": 1})

    def test_a_refused_output_raises_step_error(self):
        refused = {"reason": "output_schema_mismatch", "path": ["answer"], "error": "type", "output": {"answer": 1}}
        client = FakeClient([{"state": "new"}, {"state": "failed", "result": refused}])
        ctx = Context(client, IDENTITY, {})
        schema = {"type": "object", "required": ["answer"]}
        with self.assertRaises(StepError) as raised:
            ctx.step("ask", "read_only", lambda: {"answer": 1}, output_schema=schema)
        self.assertEqual(raised.exception.result["reason"], "output_schema_mismatch")
        self.assertEqual(client.calls[0][1]["output_schema"], schema)

    def test_map_runs_items_as_journaled_calls_concurrently_in_order(self):
        import threading
        lock, calls, running, peak = threading.Lock(), [], [0], [0]

        class Recording:
            def post(self, path, body, timeout=None):
                with lock:
                    calls.append((path, body))
                if path.endswith("journal_begin"):
                    key = body["key"]
                    if key == "double/1":
                        return {"state": "completed", "result": "recorded"}
                    return {"state": "new", "idempotency_key": "k-" + key}
                return {"state": "completed"}

        ctx = Context(Recording(), IDENTITY, {})

        def double(n):
            with lock:
                running[0] += 1
                peak[0] = max(peak[0], running[0])
            time.sleep(0.05)
            with lock:
                running[0] -= 1
            return n * 2

        self.assertEqual(ctx.map("double", [1, 2, 3, 4, 5], double, concurrency=2), [2, "recorded", 6, 8, 10])
        self.assertEqual(peak[0], 2)
        begins = {b["key"]: b for p, b in calls if p.endswith("journal_begin")}
        self.assertEqual(sorted(begins), ["double/0", "double/1", "double/2", "double/3", "double/4"])
        self.assertEqual(begins["double/3"]["input"], 4)
        # A two-argument function gets the call's idempotency key.
        self.assertEqual(ctx.map("keyed", ["a"], lambda item, key: f"{item}:{key}"), ["a:k-keyed/0"])
        self.assertEqual(ctx.parallel({"x": lambda: 1, "y": lambda: 2}), {"x": 1, "y": 2})

    def test_map_raises_the_first_failure_after_the_rest_finish(self):
        class Fake:
            def post(self, path, body, timeout=None):
                if path.endswith("journal_begin"):
                    return {"state": "new", "idempotency_key": "k"}
                return {"state": "completed"}

        ctx = Context(Fake(), IDENTITY, {})
        finished = []

        def work(n):
            if n in (1, 3):
                raise StepFailure({"bad": n})
            time.sleep(0.02)
            finished.append(n)
            return n

        with self.assertRaises(StepError) as raised:
            ctx.map("w", [0, 1, 2, 3], work, concurrency=4)
        self.assertEqual(raised.exception.result, {"bad": 1})
        self.assertEqual(sorted(finished), [0, 2])
        with self.assertRaises(ValueError):
            ctx.map("w", [1], work, concurrency=0)

    def test_map_settles_or_stops_early_when_asked(self):
        class Fake:
            def post(self, path, body, timeout=None):
                if path.endswith("journal_begin"):
                    return {"state": "new", "idempotency_key": "k"}
                return {"state": "completed"}

        ctx = Context(Fake(), IDENTITY, {})

        def work(n):
            if n == 1:
                raise StepFailure({"bad": n})
            return n * 10

        self.assertEqual(ctx.map("s", [0, 1, 2], work, settle=True),
                         [{"ok": True, "value": 0}, {"ok": False, "error": {"bad": 1}}, {"ok": True, "value": 20}])
        self.assertEqual(ctx.parallel({"a": lambda: 1, "b": lambda: work(1)}, settle=True)["b"],
                         {"ok": False, "error": {"bad": 1}})
        # One at a time and failing fast: nothing starts after item 1 fails.
        started = []

        def tracked(n):
            started.append(n)
            return work(n)

        self.assertEqual(ctx.map("f", [0, 1, 2, 3], tracked, concurrency=1, settle=True, fail_fast=True),
                         [{"ok": True, "value": 0}, {"ok": False, "error": {"bad": 1}},
                          {"ok": False, "skipped": True}, {"ok": False, "skipped": True}])
        self.assertEqual(started, [0, 1])
        with self.assertRaises(StepError):
            ctx.map("g", [0, 1, 2], tracked, concurrency=1, fail_fast=True)
        # An exception the journal does not record still fails the attempt.
        with self.assertRaises(ZeroDivisionError):
            ctx.map("z", [0], lambda n: 1 / n, settle=True)

    def test_fan_out_spawns_one_child_per_input_and_joins_them(self):
        client = FakeClient([{"state": "completed", "result": {"workflow_id": "c0"}},
                             {"state": "completed", "result": {"workflow_id": "c1"}},
                             {"state": "completed", "result": {"f/0": {"status": "completed", "output": 1},
                                                               "f/1": {"status": "completed", "output": 2}}}])
        ctx = Context(client, IDENTITY, {})
        self.assertEqual([r["output"] for r in ctx.fan_out("f", "leaf", [{"n": 1}, {"n": 2}])], [1, 2])
        self.assertEqual(client.calls[2][1]["keys"], ["f/0", "f/1"])
        self.assertEqual(client.calls[0][1]["child"], "leaf")

    def test_wait_sends_its_signal_schema_when_given_one(self):
        client = FakeClient([{"state": "completed", "result": {"ok": True}}, {"state": "completed", "result": 1}])
        ctx = Context(client, IDENTITY, {})
        self.assertEqual(ctx.wait("approval", "approved", 1000, schema={"type": "object"}), (True, {"ok": True}))
        self.assertEqual(client.calls[0][1], {**IDENTITY, "key": "approval", "kind": "wait", "signal_name": "approved",
                                              "timeout_ms": 1000, "signal_schema": {"type": "object"}})
        ctx.wait("plain", "go", 1000)
        self.assertNotIn("signal_schema", client.calls[1][1])

    def test_ask_sends_the_question_and_returns_the_answer_or_a_timeout(self):
        client = FakeClient([{"state": "completed", "result": {"ok": True}, "wait_outcome": "signalled"},
                             {"state": "completed", "result": None, "wait_outcome": "timed_out"}])
        ctx = Context(client, IDENTITY, {})
        self.assertEqual(ctx.ask("refund", {"amount": 5}, answer_schema={"type": "object"}, timeout_ms=1000),
                         (True, {"ok": True}))
        self.assertEqual(client.calls[0][1], {**IDENTITY, "key": "refund", "kind": "ask", "question": {"amount": 5},
                                              "timeout_ms": 1000, "answer_schema": {"type": "object"}})
        self.assertEqual(ctx.ask("note", "Anything?"), (False, None))
        self.assertNotIn("answer_schema", client.calls[1][1])
        self.assertEqual(client.calls[1][1]["timeout_ms"], 604_800_000)

    def test_a_failed_call_reports_how_long_the_provider_asked_to_wait(self):
        class ProviderError(Exception):
            def __init__(self, headers):
                super().__init__("429")
                self.response = type("Response", (), {"headers": headers})()

        class HeadersError(Exception):
            headers = {"Retry-After": "2"}

        in_a_minute = email.utils.formatdate(time.time() + 60, usegmt=True)
        for error, expected in [
            (Failed({"reason": "rate_limited"}, retry_after_ms=1500), 1500),
            (Failed({}, retry_after_ms=10**12), 86_400_000),
            (ProviderError({"retry-after": "30"}), 30_000),
            (ProviderError({"retry-after": "0.0005"}), 1),
            (ProviderError({"retry-after": "30", "retry-after-ms": "1200"}), 1200),
            (ProviderError({"retry-after": in_a_minute}), range(55_000, 61_000)),
            (HeadersError(), 2000),
            # Nothing usable: the policy's own backoff applies.
            (ProviderError({"retry-after": "soon"}), None),
            (ProviderError({"retry-after": "-1"}), None),
            (ProviderError({"retry-after": "nan"}), None),
            (ProviderError({}), None),
            (ProviderError("no mapping"), None),
            (ValueError("down"), None),
        ]:
            client = FakeClient([{"state": "new"}, {"state": "yield"}])

            def call():
                raise error

            with self.assertRaises(Yield):
                Context(client, IDENTITY, {}).step("model", "billable", call, retry={"max_attempts": 2})
            sent = client.calls[1][1].get("retry_after_ms")
            if isinstance(expected, range):
                self.assertIn(sent, expected)
            else:
                self.assertEqual(sent, expected, repr(error))

    def test_a_call_with_a_retry_policy_runs_again_until_loom_says_no(self):
        exhausted = {"reason": "retries_exhausted", "tries": 2, "error": {"type": "ValueError", "message": "down"}}
        client = FakeClient([{"state": "new"}, {"state": "retry", "retry_after_ms": 1},
                             {"state": "retry", "retry_after_ms": 1}, {"state": "new"},
                             {"state": "failed", "result": exhausted}])
        ctx = Context(client, IDENTITY, {})
        runs = []

        def send():
            runs.append(1)
            raise ValueError("down")

        with self.assertRaises(StepError) as raised:
            ctx.step("send", "read_only", send, retry={"max_attempts": 2}, wait_ms=500)
        self.assertEqual(raised.exception.result, exhausted)
        self.assertEqual(len(runs), 2)
        self.assertEqual(client.calls[0][1]["retry"], {"max_attempts": 2})
        self.assertEqual(client.calls[0][1]["wait_ms"], 500)
        self.assertEqual(client.calls[1][1], {**IDENTITY, "key": "send", "outcome": "retry",
                                              "result": {"type": "ValueError", "message": "down"}})
        slow = Context(FakeClient([{"state": "new"}, {"state": "yield"}]), IDENTITY, {})
        with self.assertRaises(Yield):
            slow.step("send", "read_only", send, retry={"max_attempts": 2})
        plain = Context(FakeClient([{"state": "new"}]), IDENTITY, {})
        with self.assertRaises(ValueError):
            plain.step("send", "read_only", send)

    def test_patched_asks_for_a_patch_marker(self):
        client = FakeClient([{"state": "completed", "result": True}, {"state": "completed", "result": False}])
        ctx = Context(client, IDENTITY, {})
        self.assertTrue(ctx.patched("dedupe"))
        self.assertFalse(ctx.patched("other"))
        self.assertEqual(client.calls[0][1], {**IDENTITY, "key": "patch:dedupe", "kind": "patch"})

    def test_detached_spawn_asks_for_a_top_level_run(self):
        client = FakeClient([{"state": "completed", "result": {"workflow_id": "bg"}},
                             {"state": "completed", "result": {"workflow_id": "fg"}}])
        ctx = Context(client, IDENTITY, {})
        self.assertEqual(ctx.spawn("bg", "leaf", detached=True), "bg")
        self.assertEqual(ctx.spawn("fg", "leaf"), "fg")
        self.assertIs(client.calls[0][1]["detached"], True)
        self.assertNotIn("detached", client.calls[1][1])

    def test_paused_run_ends_the_attempt_at_a_call(self):
        ctx = Context(FakeClient([{"state": "yield"}]), IDENTITY, {})
        with self.assertRaises(Yield):
            ctx.step("charge", "idempotent_mutation", lambda: self.fail("ran while paused"))

    def test_new_step_runs_and_commits(self):
        client = FakeClient([{"state": "new"}, {"state": "completed"}])
        ctx = Context(client, IDENTITY, {})
        self.assertEqual(ctx.step("plan", "read_only", lambda: [1, 2], input={"q": 1}), [1, 2])
        self.assertEqual(client.calls[0][1]["input"], {"q": 1})
        self.assertEqual(client.calls[1][1], {**IDENTITY, "key": "plan", "outcome": "completed", "result": [1, 2]})

    def test_step_failure_is_recorded_and_raised(self):
        client = FakeClient([{"state": "new"}, {"state": "failed"}])
        ctx = Context(client, IDENTITY, {})

        def boom():
            raise StepFailure({"code": 429})

        with self.assertRaises(StepError) as raised:
            ctx.step("call", "billable", boom)
        self.assertEqual(raised.exception.result, {"code": 429})
        self.assertEqual(client.calls[1][1]["outcome"], "failed")

    def test_one_argument_step_function_gets_the_idempotency_key(self):
        client = FakeClient([{"state": "new", "idempotency_key": "loom_abc"}, {"state": "completed"}])
        ctx = Context(client, IDENTITY, {})
        self.assertEqual(ctx.step("charge", "idempotent_mutation", lambda key: key), "loom_abc")
        self.assertEqual(Context(FakeClient([{"state": "new"}, {}]), IDENTITY, {}).step("x", "read_only", lambda: 5), 5)

    def test_reconcile_settles_an_entry_a_lost_attempt_left_open(self):
        from loom_worker import UnresolvedEffect, run_handler
        unknown = {"state": "unknown", "idempotency_key": "loom_k"}

        def never():
            raise AssertionError("re-sent")

        found = FakeClient([unknown, {"state": "completed"}])
        self.assertEqual(Context(found, IDENTITY, {}).step(
            "send", "uncertain_mutation", never, reconcile=lambda key: {"completed": {"id": key}}), {"id": "loom_k"})
        self.assertEqual(found.calls[1][1]["result"], {"id": "loom_k"})
        fresh = FakeClient([unknown, {"state": "completed"}])
        self.assertEqual(Context(fresh, IDENTITY, {}).step(
            "send", "uncertain_mutation", lambda: 7, reconcile=lambda key: {"not_started": True}), 7)
        with self.assertRaises(StepError):
            Context(FakeClient([unknown, {"state": "failed"}]), IDENTITY, {}).step(
                "send", "uncertain_mutation", lambda: 1, reconcile=lambda key: {"failed": {"bounced": True}})
        for reconcile in (None, lambda key: None):
            with self.assertRaises(UnresolvedEffect):
                Context(FakeClient([unknown]), IDENTITY, {}).step("send", "uncertain_mutation", lambda: 1,
                                                                  reconcile=reconcile)
        ctx = Context(FakeClient([unknown]), IDENTITY, {})
        completion = run_handler(lambda c: c.step("send", "uncertain_mutation", lambda: 1), ctx)
        self.assertEqual((completion["outcome"], completion["output"]),
                         ("uncertain", {"reason": "unresolved_effect", "key": "send"}))

    def test_by_default_an_unsettled_effect_is_recorded_uncertain_and_raised(self):
        from loom_worker import EffectUncertain
        unknown = {"state": "unknown", "idempotency_key": "loom_k", "on_unresolved": "surface"}
        client = FakeClient([unknown, {"state": "uncertain"}])
        with self.assertRaises(EffectUncertain) as raised:
            Context(client, IDENTITY, {}).step("send", "uncertain_mutation", lambda: self.fail("re-sent"),
                                               reconcile=lambda key: None)
        recorded = {"reason": "outcome_unknown", "idempotency_key": "loom_k"}
        self.assertIsInstance(raised.exception, StepError)
        self.assertEqual((raised.exception.result, raised.exception.idempotency_key), (recorded, "loom_k"))
        self.assertEqual(client.calls[1], ("/v1/worker/journal_commit", {**IDENTITY, "key": "send",
                                                                        "outcome": "uncertain", "result": recorded}))
        # Later attempts get it back; unhandled, it is a final failure.
        later = {"state": "uncertain", "result": recorded}
        with self.assertRaises(EffectUncertain):
            Context(FakeClient([later]), IDENTITY, {}).step("send", "uncertain_mutation", lambda: 1)
        completion = run_handler(lambda c: c.step("send", "uncertain_mutation", lambda: 1),
                                 Context(FakeClient([later]), IDENTITY, {}))
        self.assertEqual((completion["outcome"], completion["retryable"], completion["output"]),
                         ("failed", False, {**recorded, "key": "send"}))

    def test_the_worker_renews_at_least_three_times_per_granted_lease(self):
        from loom_worker.worker import renew_every
        self.assertEqual([renew_every(10.0, 30000), renew_every(10.0, 3000), renew_every(10.0, None)],
                         [10.0, 1.0, 10.0])

    def test_wait_for_event_records_the_filter_and_returns_the_event(self):
        client = FakeClient([{"state": "yield"}])
        with self.assertRaises(Yield):
            Context(client, IDENTITY, {}).wait_for_event("paid", "payment.completed", 1000,
                                                         match=[{"path": ["order"], "equals": "A-1"}])
        self.assertEqual(client.calls[0][1], {**IDENTITY, "key": "paid", "kind": "event",
                                              "event_type": "payment.completed",
                                              "filter": [{"path": ["order"], "equals": "A-1"}], "timeout_ms": 1000})
        event = {"id": "e3", "type": "payment.completed", "payload": {"order": "A-1"}}
        done = Context(FakeClient([{"state": "completed", "result": event, "wait_outcome": "signalled"}]),
                       IDENTITY, {})
        self.assertEqual(done.wait_for_event("paid", "payment.completed", 1000), (True, event))

    def test_continue_as_new_completes_the_step_with_the_successor(self):
        from loom_worker import run_handler
        client = FakeClient([{"state": "completed", "result": {"workflow_id": "wf-next"}}])
        completion = run_handler(lambda c: c.continue_as_new({"turn": 2}), Context(client, IDENTITY, {}))
        self.assertEqual((completion["outcome"], completion["output"]), ("completed", {"continued_as": "wf-next"}))
        self.assertEqual(client.calls[0][1], {**IDENTITY, "key": "loom:continue", "kind": "continue", "input": {"turn": 2}})
        with self.assertRaises(StepError):
            Context(FakeClient([{"state": "failed", "result": {}}]), IDENTITY, {}).continue_as_new({})

    def test_a_replayed_step_that_continued_as_new_completes(self):
        from loom_worker import replay

        class Recorded:
            """A finished run whose step continued as wf-next."""
            url = "http://loom"

            def __init__(self):
                self.checks = []

            def get(self, path):
                return {"envelope": {"workflow_id": "w", "attempt_id": "a", "input": {}}, "step_status": "completed"}

            def post(self, path, body, timeout=None):
                self.checks.append(body)
                if body.get("done"):
                    return {"status": "ok", "divergences": []}
                return {"state": "completed", "result": {"workflow_id": "wf-next"}}

        recorded = Recorded()
        report = replay(recorded, "w", "s", lambda c: c.continue_as_new({"turn": 2}))
        self.assertEqual((report["status"], report["completed"], report["result"]),
                         ("ok", True, {"continued_as": "wf-next"}))
        self.assertEqual(report["requested"], ["loom:continue"])
        self.assertEqual(recorded.checks[-1], {"requested": ["loom:continue"], "done": True})

    def test_sleep_until_records_the_time_and_log_uses_the_log_channel(self):
        client = FakeClient([{"state": "yield"}])
        with self.assertRaises(Yield):
            Context(client, IDENTITY, {}).sleep_until("nap", 5000)
        self.assertEqual(client.calls[0][1], {**IDENTITY, "key": "nap", "kind": "sleep", "until_unix_ms": 5000})
        logs = FakeClient([{"sequence": 7}])
        self.assertEqual(Context(logs, IDENTITY, {}).log("info", "planned", steps=3), 7)
        self.assertEqual((logs.calls[0][1]["channel"], logs.calls[0][1]["data"]["fields"]), ("log", {"steps": 3}))

    def test_schedule_exposes_the_slot_a_scheduled_run_serves(self):
        slot = {"schedule_id": "daily", "occurrence_id": "occ-1", "kind": "backfill", "scheduled_for_unix_ms": 5}
        self.assertEqual(Context(FakeClient([]), IDENTITY, {"schedule": slot}).schedule, slot)
        self.assertIsNone(Context(FakeClient([]), IDENTITY, {}).schedule)

    def test_step_sends_a_cache_request_and_returns_a_cached_result(self):
        client = FakeClient([{"state": "completed", "result": {"answer": 42}, "cached": True}])
        ran = []
        result = Context(client, IDENTITY, {}).step("model", "billable", lambda: ran.append(1),
                                                     input={"prompt": "hi"}, cache={"ttl_ms": 60_000})
        self.assertEqual((result, ran), ({"answer": 42}, []))
        self.assertEqual(client.calls[0][1]["cache"], {"ttl_ms": 60_000})

    def test_wait_any_sends_named_branches(self):
        client = FakeClient([{"state": "completed", "result": {"name": "reply", "value": {"value": "hi"}},
                              "wait_outcome": "signalled"},
                             {"state": "completed", "result": {"name": "timeout", "value": None},
                              "wait_outcome": "timed_out"}])
        ctx = Context(client, IDENTITY, {})
        branches = {"reply": {"message": True}, "ok": {"signal": "approved", "schema": {"type": "object"}},
                    "paid": {"event": "order.paid", "match": [{"path": ["order"], "equals": "o1"}]}}
        self.assertEqual(ctx.wait_any("turn", branches, 1000), ("reply", {"value": "hi"}))
        self.assertEqual(client.calls[0][1], {**IDENTITY, "key": "turn", "kind": "wait_any", "timeout_ms": 1000,
                                              "branches": [{"name": "reply", "message": True},
                                                           {"name": "ok", "signal": "approved", "schema": {"type": "object"}},
                                                           {"name": "paid", "event": "order.paid",
                                                            "filter": [{"path": ["order"], "equals": "o1"}]}]})
        self.assertEqual(ctx.wait_any("again", branches, 10), ("timeout", None))

    def test_list_memory_and_a_put_with_a_ttl_send_their_fields(self):
        client = FakeClient([{"state": "completed", "result": {"entries": [], "next": None}},
                             {"state": "completed", "result": {"written": True, "revision": 3}}])
        ctx = Context(client, IDENTITY, {})
        self.assertEqual(ctx.list_memory("page", "notes", prefix="u1/"), {"entries": [], "next": None})
        self.assertEqual(client.calls[0][1], {**IDENTITY, "key": "page", "kind": "memory_list", "store": "notes",
                                              "prefix": "u1/", "after": "", "limit": 20})
        ctx.put_memory("save", "session", "s1", 1, ttl_ms=60_000)
        self.assertEqual(client.calls[1][1]["ttl_ms"], 60_000)

    def test_update_memory_reads_again_after_a_competing_write(self):
        client = FakeClient([{"state": "completed", "result": {"value": {"visits": 1}, "revision": 4}},
                             {"state": "completed", "result": {"written": False, "revision": 7}},
                             {"state": "completed", "result": {"value": {"visits": 5}, "revision": 7}},
                             {"state": "completed", "result": {"written": True, "revision": 8}}])
        ctx = Context(client, IDENTITY, {})
        seen = []

        def bump(value):
            seen.append(value)
            return {"visits": (value or {}).get("visits", 0) + 1}

        self.assertEqual(ctx.update_memory("visit", "profiles", "u1", bump),
                         {"value": {"visits": 6}, "revision": 8})
        self.assertEqual(seen, [{"visits": 1}, {"visits": 5}])
        self.assertEqual([c[1]["key"] for c in client.calls], ["visit:get:0", "visit:put:0", "visit:get:1", "visit:put:1"])
        self.assertEqual(client.calls[1][1], {**IDENTITY, "key": "visit:put:0", "kind": "memory_put", "store": "profiles",
                                              "memory_key": "u1", "value": {"visits": 2}, "expected_revision": 4})

    def test_rate_limit_retries_in_the_worker_then_yields_and_settles(self):
        client = FakeClient([{"state": "retry", "retry_after_ms": 5},
                             {"state": "completed", "result": {"units": 3, "remaining": 7}},
                             {"state": "yield"}])
        ctx = Context(client, IDENTITY, {})
        self.assertEqual(ctx.rate_limit("tokens", "tpm", units=3, limit_key="u1", wait_ms=1000),
                         {"units": 3, "remaining": 7})
        first = client.calls[0][1]
        self.assertEqual({**first, "wait_ms": 0}, {**IDENTITY, "key": "tokens", "kind": "rate_limit",
                                                   "limiter": "tpm", "units": 3, "limit_key": "u1", "wait_ms": 0})
        with self.assertRaises(Yield):
            ctx.rate_limit("more", "tpm", wait_ms=0)
        settle = FakeClient([{"state": "completed", "result": {"delta": -2}}])
        self.assertEqual(Context(settle, IDENTITY, {}).settle_rate_limit("tokens", 1), {"delta": -2})
        self.assertEqual(settle.calls[0][1], {**IDENTITY, "key": "tokens:settle", "kind": "rate_limit_settle",
                                              "acquired_key": "tokens", "units": 1})

    def test_circuit_breaker_step_retries_in_the_worker_then_yields(self):
        client = FakeClient([{"state": "retry", "retry_after_ms": 5},
                             {"state": "new", "idempotency_key": "k"},
                             {},
                             {"state": "yield"}])
        ctx = Context(client, IDENTITY, {})
        ran = []
        self.assertEqual(ctx.step("model", "billable", lambda: ran.append(1) or {"answer": 42},
                                  circuit_breaker="openai", wait_ms=1000), {"answer": 42})
        first, second, commit = (body for _, body in client.calls)
        self.assertEqual(first["circuit_breaker"], "openai")
        self.assertTrue(second["wait_ms"] <= first["wait_ms"] <= 1000)
        self.assertEqual(commit["outcome"], "completed")
        with self.assertRaises(Yield):
            ctx.step("other", "billable", lambda: ran.append(1), circuit_breaker="openai", wait_ms=0)
        self.assertEqual(ran, [1])

    def test_step_sends_its_saga_undo(self):
        client = FakeClient([{"state": "new", "idempotency_key": "k"}, {}])
        ctx = Context(client, IDENTITY, {})
        ctx.step("charge", "idempotent_mutation", lambda: {"charge_id": "ch_1"},
                 compensate={"operation": "payments.refund", "version": "1", "input": {"amount": 5}})
        self.assertEqual(client.calls[0][1]["compensate"],
                         {"operation": "payments.refund", "operation_version": "1", "input": {"amount": 5}})

    def test_receive_returns_a_message_or_none(self):
        message = {"message_id": "a", "sequence": 1, "value": "hi", "sent_at_unix_ms": 5}
        client = FakeClient([{"state": "completed", "result": message}, {"state": "completed", "result": None}])
        ctx = Context(client, IDENTITY, {})
        self.assertEqual(ctx.receive("m1", 1000), message)
        self.assertIsNone(ctx.receive("m2", 0))
        self.assertEqual((client.calls[0][1]["kind"], client.calls[0][1]["timeout_ms"]), ("receive", 1000))

    def test_set_metadata_posts_one_set_update(self):
        client = FakeClient([{"metadata": {"phase": "indexing"}}])
        self.assertEqual(Context(client, IDENTITY, {}).set_metadata("phase", "indexing"), {"phase": "indexing"})
        self.assertEqual(client.calls[0], ("/v1/worker/metadata", {**IDENTITY, "updates": [
            {"op": "set", "key": "phase", "value": "indexing"}]}))

    def test_the_codec_server_decodes_values_for_the_dashboard_origin_only(self):
        try:
            from loom_worker import AesGcmCodec
            codec = AesGcmCodec({"k1": bytes(range(32))}, "k1")
        except ImportError:
            self.skipTest("cryptography is not installed")
        from loom_worker import CodecServer
        sealed = codec.encode({"a": 1, "s": "héllo"})
        origin = "https://loom.example.com"
        signed_in = [True]
        server = CodecServer(codec, origin, authorize=lambda method, headers: signed_in[0])
        post = lambda body, headers={"Origin": origin}, path="/codec/decode": server.handle(
            "POST", path, headers, json.dumps(body).encode())
        status, headers, payload = post({"values": [sealed, "plain"]})
        self.assertEqual((status, headers["access-control-allow-origin"]), (200, origin))
        self.assertEqual(json.loads(payload), {"values": [{"a": 1, "s": "héllo"}, "plain"]})
        self.assertEqual(server.handle("OPTIONS", "/codec/decode", {"origin": origin}, b"")[0], 204)
        self.assertEqual(server.handle("OPTIONS", "/codec/decode", {"origin": "https://evil"}, b"")[0], 403)
        self.assertEqual(post({"values": [sealed]}, {"origin": "https://evil"})[0], 403)
        self.assertEqual(post({"values": []})[0], 400)
        self.assertEqual(post({"values": [sealed]}, path="/codec/encode")[0], 404)
        tampered = {"loom:encrypted": {**sealed["loom:encrypted"], "kid": "k9"}}
        self.assertEqual(json.loads(post({"values": [tampered]})[2]), {"error": "decode_failed"})
        signed_in[0] = False
        self.assertEqual(post({"values": [sealed]})[0], 401)
        with self.assertRaises(TypeError):
            CodecServer(codec, [])

    def test_an_encrypting_codec_keeps_payloads_from_loom(self):
        try:
            from loom_worker import AesGcmCodec, is_encrypted
            codec = AesGcmCodec({"k1": bytes(range(32))}, "k1")
        except ImportError:
            self.skipTest("cryptography is not installed")
        # The vector the JavaScript and Go SDKs check too.
        self.assertEqual(codec.encode({"a": 1, "s": "héllo"}), {"loom:encrypted": {
            "v": 1, "alg": "A256GCM", "kid": "k1", "iv": "SOA3gpswRfuVYk5L",
            "data": "Ra9Ddbdc0SoDDzU_D5XUtfi2NcnPNV-pC3PysRfzAcexSKKb"}})

        secret = codec.encode({"ssn": "123"})
        first = FakeClient([{"state": "new"}, {}])
        ctx = Context(first, IDENTITY, {"input": {"workflow": secret}}, codec)
        self.assertEqual(ctx.workflow_input, {"ssn": "123"})
        self.assertEqual(ctx.step("look", "read_only", lambda: {"found": True}, input={"q": "x"}), {"found": True})
        begin, commit = first.calls[0][1], first.calls[1][1]
        self.assertTrue(is_encrypted(begin["input"]) and is_encrypted(commit["result"]))
        self.assertEqual(begin["input"], codec.encode({"q": "x"}))

        again = Context(FakeClient([{"state": "completed", "result": commit["result"]}]), IDENTITY, {}, codec)
        self.assertEqual(again.step("look", "read_only", lambda: self.fail("ran again"), input={"q": "x"}),
                         {"found": True})
        done = run_handler(lambda c: {"answer": 42}, Context(FakeClient([]), IDENTITY, {}, codec))
        self.assertEqual(codec.decode(done["output"]), {"answer": 42})
        logging.disable(logging.CRITICAL)
        try:
            lost = run_handler(lambda c: 1 / 0, Context(FakeClient([]), IDENTITY, {}, codec))
        finally:
            logging.disable(logging.NOTSET)
        self.assertEqual(lost["output"], {"reason": "executor_failed"})
        with self.assertRaisesRegex(ValueError, "no key for kid k1"):
            AesGcmCodec({"k2": bytes(32)}, "k2").decode(secret)

    def test_create_waitpoint_returns_the_token_and_url(self):
        client = FakeClient([{"state": "completed", "result": {"token": "wp_abc"}}])
        client.url = "http://loom.test"
        self.assertEqual(Context(client, IDENTITY, {}).create_waitpoint("link", "approved"),
                         {"token": "wp_abc", "url": "http://loom.test/v1/waitpoints/wp_abc"})
        self.assertEqual(client.calls[0][1]["kind"], "token")

    def test_lifecycle_hooks_wrap_the_handler_and_see_the_outcome(self):
        seen = []

        def outer(ctx, nxt):
            seen.append("outer")
            value = nxt()
            seen.append("outer done")
            return value

        def complete(ctx, completion):
            seen.append("complete")
            raise RuntimeError("ignored")

        hooks = Hooks(on_start=lambda ctx: seen.append("start"),
                      on_success=lambda ctx, output: seen.append(f"success {output}"),
                      on_failure=lambda ctx, c: seen.append(f"failure {c['outcome']}"),
                      on_wait=lambda ctx, c: seen.append(f"wait {c['receipt_ref']}"),
                      on_complete=complete, middleware=[outer])
        ctx = lambda: Context(FakeClient([{"state": "yield"}]), IDENTITY, {})  # noqa: E731
        logging.disable(logging.CRITICAL)
        try:
            self.assertEqual(run_handler(lambda c: 7, ctx(), hooks=hooks)["outcome"], "completed")
            self.assertEqual(seen, ["outer", "start", "outer done", "success 7", "complete"])
            seen.clear()
            run_handler(lambda c: c.sleep("nap", 10), ctx(), hooks=hooks)
            self.assertEqual(seen, ["outer", "start", "wait loom:yield:nap", "complete"])
            seen.clear()

            def broken(ctx):
                raise RuntimeError("no database")

            hooks.on_start = broken
            self.assertEqual(run_handler(lambda c: 7, ctx(), hooks=hooks)["outcome"], "uncertain")
            self.assertEqual(seen, ["outer", "failure uncertain", "complete"])
        finally:
            logging.disable(logging.NOTSET)

    def test_unknown_effect_is_rejected_locally(self):
        with self.assertRaises(ValueError):
            Context(FakeClient([]), IDENTITY, {}).step("k", "magic", lambda: 1)

    def test_pauses_yield_then_return(self):
        with self.assertRaises(Yield):
            Context(FakeClient([{"state": "yield"}]), IDENTITY, {}).sleep("nap", 10)
        done = Context(FakeClient([{"state": "completed", "result": {"ok": 1}, "wait_outcome": "signalled"}]), IDENTITY, {})
        self.assertEqual(done.wait("w", "go", 10), (True, {"ok": 1}))
        timed = Context(FakeClient([{"state": "completed", "result": None, "wait_outcome": "timed_out"}]), IDENTITY, {})
        self.assertEqual(timed.wait("w", "go", 10), (False, None))

    def test_yield_is_not_swallowed_by_broad_except(self):
        ctx = Context(FakeClient([{"state": "yield"}]), IDENTITY, {})
        with self.assertRaises(Yield):
            try:
                ctx.join("all", ["a"])
            except Exception:  # noqa: BLE001 - must not catch Yield
                self.fail("Yield was caught as Exception")


class CompletionTest(unittest.TestCase):
    def setUp(self):
        self.worker = Worker(FakeClient([]), {("op", "1"): lambda ctx: None})
        self.ctx = Context(FakeClient([]), IDENTITY, {"generation": 1})

    def outcome(self, handler):
        return self.worker._run(handler, self.ctx)

    def test_value_yield_failure_and_exception_map_to_outcomes(self):
        self.assertEqual(self.outcome(lambda c: {"ok": 1})["outcome"], "completed")

        def sleeps(c):
            raise Yield("nap")

        self.assertEqual(self.outcome(sleeps), {"outcome": "yielded", "output": None, "receipt_ref": "loom:yield:nap"})

        def fails(c):
            raise Failed({"bad": True}, retryable=False, retry_after_ms=50)

        failed = self.outcome(fails)
        self.assertEqual((failed["outcome"], failed["retryable"], failed["retry_after_ms"]), ("failed", False, 50))

        def crashes(c):
            raise RuntimeError("lost")

        self.assertEqual(self.outcome(crashes)["output"], {"reason": "executor_failed"})


class DefinitionsTest(unittest.TestCase):
    GOLDEN = os.path.join(os.path.dirname(__file__), "..", "..", "..", "scripts", "fixtures", "definitions",
                          "every_kind.json")

    @staticmethod
    def every_kind():
        from loom_worker.definitions import Workflow
        leaf = Workflow("leaf", "1").operation("echo", "leaf.echo", "1")
        return (Workflow("every-kind", "1", description="Every step kind, built the same way by each SDK.",
                         input_schema={"type": "object"}, limits={"max_steps": 32})
                .operation("plan", "agent.plan", "1", input={"n": 1}, retry={"max_attempts": 3, "initial_delay_ms": 100},
                           output_schema={"type": "object"}, timeout_ms=60000,
                           spawn={"max_children": 2, "definitions": [{"name": "leaf", "definition": leaf}]})
                .gate("review", "default", after="plan")
                .wait("approval", "approved", 3600000, after="review", on_timeout="continue")
                .sleep("nap", 1000, after="approval")
                .child("sub", leaf, input={"x": 1}, after="nap")
                .map("each", {"step": "plan", "path": ["items"]}, leaf, 10, after="plan", on_item_failure="continue")
                .loop("refine", {"operation": "agent.gen", "operation_version": "1", "input": {}},
                      {"operation": "agent.check", "operation_version": "1", "input": {}}, 3, 2, after="sub")
                .operation("done", "agent.done", "1", after=["refine", "each", "approval"],
                           run_if={"step": "approval", "path": ["timed_out"], "equals": False}))

    def test_the_builder_gives_the_shared_definition_every_sdk_gives(self):
        with open(self.GOLDEN) as golden:
            self.assertEqual(self.every_kind().to_dict(), json.load(golden))

    def test_ids_dependencies_and_cycles_are_checked(self):
        from loom_worker.definitions import Workflow
        with self.assertRaises(ValueError):
            Workflow("w", "1").sleep("a", 1).sleep("a", 2)
        with self.assertRaisesRegex(ValueError, "unknown step"):
            Workflow("w", "1").sleep("a", 1, after="nope").to_dict()
        with self.assertRaisesRegex(ValueError, "cycle"):
            Workflow("w", "1").sleep("a", 1, after="b").sleep("b", 1, after="a").to_dict()
        with self.assertRaises(ValueError):
            Workflow("w", "1").to_dict()

    def test_definitions_are_saved_and_exported_for_the_server(self):
        import tempfile
        from loom_worker import definitions
        directory = tempfile.mkdtemp()
        workflow = self.every_kind()
        path = workflow.save(directory)
        self.assertEqual(os.path.basename(path), "every-kind-1.json")
        with open(path) as saved:
            self.assertEqual(json.load(saved), workflow.to_dict())
        paths = definitions.export([workflow], directory, operations={"agent.plan@1": {"effect": "billable"}})
        self.assertEqual([os.path.basename(p) for p in paths], ["every-kind-1.json", "operations.json"])
        with self.assertRaises(ValueError):
            definitions.export([workflow, self.every_kind()], directory)
        # The CLI writes every Workflow a module defines.
        module_dir = tempfile.mkdtemp()
        with open(os.path.join(module_dir, "my_workflows.py"), "w") as module:
            module.write("from loom_worker.definitions import Workflow\n"
                         "nightly = Workflow('nightly', '2').sleep('nap', 1000)\n")
        sys.path.insert(0, module_dir)
        out = tempfile.mkdtemp()
        import contextlib
        import io
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(definitions.main(["my_workflows", out]), 0)
        finally:
            sys.path.remove(module_dir)
        self.assertEqual(os.listdir(out), ["nightly-2.json"])


class OffloadingCodecTest(unittest.TestCase):
    # The same value gives the same reference in every SDK.
    FIXTURE = {"text": "x" * 1000, "b": 1, "a": [1, 2]}
    FIXTURE_SHA = "2bcad76e88a4bbeddd5c0b30b05d7af0402012e3e61ca9baaf222300add9cee4"

    def setUp(self):
        import tempfile
        from loom_worker import FileBlobStore, OffloadingCodec
        self.dir = tempfile.mkdtemp()
        self.store = FileBlobStore(self.dir)
        self.codec = OffloadingCodec(self.store, threshold_bytes=256)

    def test_large_values_are_stored_and_small_ones_stay_inline(self):
        from loom_worker import is_offloaded
        self.assertEqual(self.codec.encode({"small": 1}), {"small": 1})
        ref = self.codec.encode(self.FIXTURE)
        self.assertTrue(is_offloaded(ref))
        self.assertEqual(ref["loom:offloaded"], {"v": 1, "sha256": self.FIXTURE_SHA, "size": 1027})
        # Key order does not change the reference; a reference passes through.
        self.assertEqual(self.codec.encode({"a": [1, 2], "b": 1, "text": "x" * 1000}), ref)
        self.assertEqual(self.codec.encode(ref), ref)
        self.assertEqual(self.codec.decode({"out": [ref, 2]}), {"out": [self.FIXTURE, 2]})
        with self.assertRaises(ValueError):
            type(self.codec)(self.store, threshold_bytes=100)

    def test_a_changed_blob_is_refused(self):
        import os
        from loom_worker import OffloadingCodec
        ref = self.codec.encode(self.FIXTURE)
        with open(os.path.join(self.dir, self.FIXTURE_SHA), "wb") as blob:
            blob.write(b'{"text":"tampered"}')
        with self.assertRaises(ValueError):
            OffloadingCodec(self.store, threshold_bytes=256).decode(ref)

    def test_with_encryption_the_store_holds_only_ciphertext(self):
        import os
        try:
            from loom_worker import AesGcmCodec, OffloadingCodec
            inner = AesGcmCodec({"k1": bytes(range(32))}, "k1")
        except ImportError:
            self.skipTest("cryptography is not installed")
        codec = OffloadingCodec(self.store, threshold_bytes=256, inner=inner)
        secret = {"secret": "card 4242 " * 100}
        ref = codec.encode(secret)
        with open(os.path.join(self.dir, ref["loom:offloaded"]["sha256"]), "rb") as blob:
            stored = blob.read()
        self.assertIn(b"loom:encrypted", stored)
        self.assertNotIn(b"4242", stored)
        self.assertEqual(codec.decode(ref), secret)
        self.assertEqual(codec.encode({"tiny": 1})["loom:encrypted"]["v"], 1)


class LostAttemptTest(unittest.TestCase):
    def test_an_attempt_loom_says_is_lost_is_abandoned_without_a_completion(self):
        from loom_worker import LoomError

        class Lost:
            def __init__(self):
                self.paths = []

            def post(self, path, body, timeout=None):
                self.paths.append(path)
                if path == "/v1/worker/claim":
                    return {"envelope": {"operation": "op", "operation_version": "1", "input": {}}}
                if path == "/v1/worker/journal_begin":
                    raise LoomError(409, "lease_expired")
                return {}

        client = Lost()
        worker = Worker(client, {("op", "1"): lambda ctx: ctx.step("charge", "idempotent_mutation", lambda: 1)})
        logging.disable(logging.CRITICAL)
        try:
            self.assertTrue(worker.handle({"workflow_id": "w", "attempt_id": "a"}))
        finally:
            logging.disable(logging.NOTSET)
        self.assertNotIn("/v1/worker/complete", client.paths)


class PlacementTest(unittest.TestCase):
    def test_labels_and_instance_go_with_discovery_and_claims(self):
        client = FakeClient([
            {"attempts": [{"workflow_id": "w", "attempt_id": "a"}], "scan_complete": True},
            {"error": "taken"},
        ])
        worker = Worker(client, {("op", "1"): lambda c: None}, name="w-1", labels={"gpu": "a100"}, build_id="v7")
        attempts = list(worker.discover())
        self.assertEqual(attempts, [{"workflow_id": "w", "attempt_id": "a"}])
        path, body = client.calls[0]
        self.assertEqual((path, body["labels"], body["worker_instance"]), ("/v1/worker/discover", {"gpu": "a100"}, "w-1"))
        try:
            worker.handle(attempts[0])
        except Exception:
            pass
        path, body = client.calls[1]
        self.assertEqual((path, body["labels"], body["worker_instance"]), ("/v1/worker/claim", {"gpu": "a100"}, "w-1"))
        self.assertEqual([b.get("build_id") for _, b in client.calls[:2]], ["v7", "v7"])
        self.assertNotIn("build_id", Worker(client, {("op", "1"): lambda c: None}).placement)



import asyncio  # noqa: E402
import base64 as _b64  # noqa: E402
import hashlib as _hashlib  # noqa: E402
import hmac as _hmac  # noqa: E402
import io  # noqa: E402
import json as _json  # noqa: E402
import time as _time  # noqa: E402

from loom_worker import PushHandler  # noqa: E402

SECRET = "loom-push-test-secret-0123456789"


def invocation(**envelope):
    return {"schema_version": 1, "endpoint": "fn",
            "identity": {"workflow_id": "w", "attempt_id": "a", "claim_id": "push-a"},
            "envelope": {"operation": "op", "operation_version": "1", "generation": 1,
                         "input": {"workflow": {"n": 2}}, **envelope},
            "token": "loom-push.x.y", "callback_url": "http://loom.test",
            "deadline_unix_ms": int(_time.time() * 1000) + 60_000, "invocation": 1}


def signed(body, key=SECRET.encode(), ts=None, sig=None, wid="a.1"):
    raw = _json.dumps(body).encode()
    ts = str(int(_time.time()) if ts is None else ts)
    sig = sig or _b64.b64encode(_hmac.new(key, f"{wid}.{ts}.".encode() + raw, _hashlib.sha256).digest()).decode()
    return {"Webhook-Id": wid, "Webhook-Timestamp": ts, "Webhook-Signature": "v1," + sig}, raw


class PushHandlerTest(unittest.TestCase):
    def handler(self, handlers=None, client=None, **options):
        handlers = handlers or {("op", "1"): lambda ctx: {"double": ctx.workflow_input["n"] * 2}}
        factory = (lambda url, token: client) if client else (lambda url, token: FakeClient([]))
        return PushHandler(SECRET, handlers, client_factory=factory, **options)

    def test_signed_invocation_runs_and_answers_with_the_completion(self):
        status, headers, body = self.handler().handle("POST", *signed(invocation()))
        self.assertEqual(status, 200)
        self.assertEqual(_json.loads(body), {"outcome": "completed", "output": {"double": 4},
                                             "receipt_ref": "loom-python:a"})
        status, _, body = self.handler().handle("POST", *signed(invocation(operation="other")))
        self.assertEqual(_json.loads(body)["output"], {"reason": "no_handler"})

    def test_bad_stale_and_unsigned_requests_are_refused(self):
        handler = self.handler()
        self.assertEqual(handler.handle("POST", *signed(invocation(), sig="AAAA"))[0], 401)
        self.assertEqual(handler.handle("POST", *signed(invocation(), key=b"another-secret-0123"))[0], 401)
        self.assertEqual(handler.handle("POST", *signed(invocation(), ts=int(_time.time()) - 600))[0], 401)
        self.assertEqual(handler.handle("POST", {}, b"{}")[0], 401)
        self.assertEqual(handler.handle("GET", {}, b"")[0], 405)

    def test_whsec_secrets_and_rotation(self):
        key = b"0123456789abcdef0123456789abcdef"
        handler = PushHandler(["old-secret-0123456789", "whsec_" + _b64.b64encode(key).decode()],
                              {("op", "1"): lambda ctx: 1}, client_factory=lambda u, t: FakeClient([]))
        self.assertEqual(handler.handle("POST", *signed(invocation(), key=key))[0], 200)
        with self.assertRaises(ValueError):
            PushHandler([], {("op", "1"): lambda ctx: 1})

    def test_near_the_deadline_a_new_step_pauses_instead_of_running(self):
        client = FakeClient([{"state": "yield"}])
        handler = self.handler({("op", "1"): lambda ctx: ctx.step("k", "billable", lambda: 1)},
                               client=client, reserve_ms=70_000)
        status, _, body = handler.handle("POST", *signed(invocation()))
        self.assertEqual(_json.loads(body)["outcome"], "yielded")
        self.assertEqual((client.calls[0][1]["kind"], client.calls[0][1]["key"]), ("sleep", "loom:continue/a"))

    def test_wsgi_asgi_and_lambda_adapters(self):
        headers, raw = signed(invocation())
        environ = {"REQUEST_METHOD": "POST", "CONTENT_LENGTH": str(len(raw)), "wsgi.input": io.BytesIO(raw),
                   **{"HTTP_" + k.upper().replace("-", "_"): v for k, v in headers.items()}}
        started = []
        body = b"".join(self.handler().wsgi(environ, lambda status, hs: started.append(status)))
        self.assertEqual((started, _json.loads(body)["outcome"]), (["200 OK"], "completed"))

        sent = []

        async def receive():
            return {"type": "http.request", "body": raw, "more_body": False}

        async def send(message):
            sent.append(message)

        scope = {"type": "http", "method": "POST",
                 "headers": [(k.lower().encode(), v.encode()) for k, v in headers.items()]}
        asyncio.run(self.handler().asgi(scope, receive, send))
        self.assertEqual(sent[0]["status"], 200)
        self.assertEqual(_json.loads(sent[1]["body"])["output"], {"double": 4})

        event = {"requestContext": {"http": {"method": "POST"}}, "headers": {k.lower(): v for k, v in headers.items()},
                 "body": _b64.b64encode(raw).decode(), "isBase64Encoded": True}
        result = self.handler().lambda_handler(event)
        self.assertEqual((result["statusCode"], _json.loads(result["body"])["outcome"]), (200, "completed"))



class ScheduleClientTest(unittest.TestCase):
    def test_schedule_commands_read_the_revision_and_retry_a_stale_one(self):
        from loom_worker import LoomError
        from loom_worker.client import Client

        calls, revisions = [], iter([3, 4])

        class Recording(Client):
            def get(self, path):
                calls.append(("GET", path, None))
                return {"revision": next(revisions)}

            def post(self, path, body, timeout=None):
                calls.append(("POST", path, body))
                if path.endswith("/set") and body.get("expected_revision") == 3:
                    raise LoomError(409, "stale_revision")
                return {"ok": True}

        c = Recording("http://loom", "t")
        c.set_schedule("nightly", False, "pause", "c1")
        self.assertEqual(calls[-1], ("POST", "/v1/schedules/nightly/set",
                                     {"command_id": "c1", "enabled": False, "reason": "pause", "expected_revision": 4}))
        c.trigger_schedule("nightly", "now", "c2", expected_revision=9)
        self.assertEqual(calls[-1][2]["expected_revision"], 9)
        c.create_schedule("s", "w", "1", "c3", {"x": 1}, cron="0 * * * *", start_at_unix_ms=5)
        self.assertEqual(calls[-1][2], {"command_id": "c3", "schedule_id": "s", "workflow": "w", "version": "1",
                                        "input": {"x": 1}, "reason": "created by the Python client", "timezone": "UTC",
                                        "misfire": "skip", "misfire_grace_ms": 60000, "enabled": False,
                                        "start_at_unix_ms": 5, "cron": "0 * * * *"})
        with self.assertRaises(ValueError):
            c.create_schedule("s", "w", "1", "c4", cron="0 * * * *", interval_ms=1000)
        c.create_event_trigger("t", "paid", "w", "1", "c5", match=[{"path": ["amount"], "gte": 1}])
        self.assertEqual(calls[-1][2]["filter"], [{"path": ["amount"], "gte": 1}])


class RunClientTest(unittest.TestCase):
    def test_commands_read_the_current_revision_and_values_are_encoded(self):
        from loom_worker.client import Client

        calls = []

        class Upper:
            def encode(self, v):
                return {"enc": v}

            def decode(self, v):
                return v

        class Recording(Client):
            def post(self, path, body, timeout=None):
                calls.append(("POST", path, body))
                return {"workflow_id": "w1", "runs": [{"status": "accepted"}]}

            def get(self, path):
                calls.append(("GET", path, None))
                return {"revision": 7, "status": "running"}

        c = Recording("http://loom", "t", codec=Upper())
        self.assertEqual(c.submit("c1", "research", "1", {"q": 1}, tags=["x"], delay_ms=None), "w1")
        self.assertEqual(calls[-1], ("POST", "/v1/runs", {"command_id": "c1", "workflow": "research",
                                                          "version": "1", "host_run_id": "c1",
                                                          "input": {"enc": {"q": 1}}, "tags": ["x"]}))
        c.cancel("w/1", "stop", "why")
        self.assertEqual(calls[-2], ("GET", "/v1/runs/w%2F1", None))
        self.assertEqual(calls[-1][2], {"command_id": "stop", "reason": "why", "expected_revision": 7})
        c.signal("w1", "agent", "go", 1, "s1", expected_revision=3)
        self.assertEqual(calls[-1][2]["expected_revision"], 3)
        self.assertEqual(calls[-1][2]["value"], {"enc": 1})
        self.assertEqual(c.submit_many([{"command_id": "a", "workflow": "w", "version": "1"}]),
                         [{"status": "accepted"}])
        c.resolve_step("w1", "hold", "skipped", "not needed", "r1")
        self.assertEqual(calls[-1], ("POST", "/v1/runs/w1/resolve-step",
                                     {"command_id": "r1", "step_id": "hold", "outcome": "skipped",
                                      "reason": "not needed"}))
        c.score_run("w1", "e1", "quality", 0.2, comment="wrong")
        self.assertEqual(calls[-1], ("POST", "/v1/runs/w1/scores",
                                     {"score_id": "e1", "name": "quality", "value": 0.2, "comment": "wrong"}))
        c.set_breakpoints("w1", [{"step_id": "agent", "key_prefix": "tool/refund/"}], "b1")
        self.assertEqual(calls[-1], ("POST", "/v1/runs/w1/breakpoints",
                                     {"command_id": "b1", "breakpoints": [{"step_id": "agent", "key_prefix": "tool/refund/"}]}))
        c.reschedule_timer("w1", "nap", "wake now", "m1", delay_ms=0)
        self.assertEqual(calls[-1], ("POST", "/v1/runs/w1/reschedule",
                                     {"command_id": "m1", "step_id": "nap", "reason": "wake now", "delay_ms": 0}))
        c.answer("w1", "agent", {"ok": True}, "a1", key="refund")
        self.assertEqual(calls[-1], ("POST", "/v1/runs/w1/answers",
                                     {"command_id": "a1", "step_id": "agent", "answer": {"ok": True},
                                      "key": "refund"}))


    def test_a_requests_value_and_response_go_through_the_codec(self):
        from loom_worker.client import Client

        class Sealing:
            def encode(self, v):
                return {"sealed": v}

            def decode(self, v):
                return v["sealed"] if isinstance(v, dict) and "sealed" in v else v

        sent = []

        class Recording(Client):
            def post(self, path, body, timeout=None):
                sent.append((path, body))
                return {"response": {"sealed": {"answer": "HI"}}}

        c = Recording("http://loom", "t", codec=Sealing())
        self.assertEqual(c.send_request("w1", "agent", "question", {"q": "hi"}, "r1"), {"answer": "HI"})
        self.assertEqual(sent, [("/v1/runs/w1/requests", {"request_id": "r1", "step_id": "agent",
                                                         "name": "question", "value": {"sealed": {"q": "hi"}},
                                                         "timeout_ms": 30000})])

class SignalHoldTest(unittest.TestCase):
    def test_a_signal_or_waitpoint_is_held_until_its_step_waits(self):
        from loom_worker.client import Client

        sent = []

        class Recording(Client):
            def request(self, method, path, body=None, timeout=None):
                sent.append((path, body, timeout))
                return {"revision": 7} if method == "GET" else {"accepted": True}

        client = Recording("http://loom", "t")
        client.signal("r", "a", "go", 1, "s1")
        path, body, timeout = sent[-1]
        self.assertEqual(path, "/v1/runs/r/signals")
        self.assertEqual(body, {"command_id": "s1", "step_id": "a", "signal_name": "go", "value": 1,
                                "wait_ms": 10_000, "expected_revision": 7})
        self.assertEqual(timeout, client.timeout + 10)
        client.signal("r", "a", "go", 1, "s2", expected_revision=7, wait_ms=0, wait_key="second")
        self.assertEqual((sent[-1][1]["wait_ms"], sent[-1][1]["wait_key"]), (0, "second"))
        client.complete_waitpoint("tok", {"ok": True}, wait_ms=2500)
        self.assertEqual(sent[-1][:2], ("/v1/waitpoints/tok", {"value": {"ok": True}, "wait_ms": 2500}))


class BulkClientTest(unittest.TestCase):
    def test_bulk_select_preview_and_result_routes(self):
        from loom_worker.client import Client

        calls = []

        class Recording(Client):
            def post(self, path, body):
                calls.append(("POST", path, body))
                return {}

            def get(self, path):
                calls.append(("GET", path, None))
                return {}

        c = Recording("http://loom", "t")
        c.bulk_preview("cancel", {"tag": "x"}, limit=5)
        c.bulk_select("stop", "rewind", {"status": "failed"}, "fix", step_id="b", value=None)
        c.bulk_result("a/b")
        c.rewind("r", "b", "rw", step_inputs={"b": {"q": 1}})
        self.assertEqual(calls[-1], ("POST", "/v1/runs/r/rewind", {
            "command_id": "rw", "step_id": "b", "journal": "reuse",
            "step_inputs": [{"step_id": "b", "input": {"q": 1}}]}))
        calls.pop()
        c.rewind("r", "b", "rw2", allow_active=True)
        self.assertEqual(calls.pop()[2], {"command_id": "rw2", "step_id": "b", "journal": "reuse",
                                          "allow_active": True})
        c.fork("r/1", "b", "f1", step_inputs={"b": {"q": 2}})
        self.assertEqual(calls.pop(), ("POST", "/v1/runs/r%2F1/fork", {
            "command_id": "f1", "step_id": "b", "journal": "reuse",
            "step_inputs": [{"step_id": "b", "input": {"q": 2}}]}))
        self.assertEqual(calls, [
            ("POST", "/v1/bulk/preview", {"operation": "cancel", "selection": {"tag": "x"}, "limit": 5}),
            ("POST", "/v1/bulk/select", {"command_id": "stop", "operation": "rewind",
                                         "selection": {"status": "failed"}, "reason": "fix", "step_id": "b"}),
            ("GET", "/v1/bulk-commands/a%2Fb", None)])

if __name__ == "__main__":
    unittest.main()
