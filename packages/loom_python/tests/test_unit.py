"""Journal and completion semantics against a fake transport (no server needed)."""

import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "src"))

from loom_worker import Context, Failed, StepError, StepFailure, Worker, Yield  # noqa: E402


class FakeClient:
    def __init__(self, replies):
        self.replies = list(replies)
        self.calls = []

    def post(self, path, body):
        self.calls.append((path, body))
        return self.replies.pop(0) if self.replies else {}


IDENTITY = {"workflow_id": "w", "attempt_id": "a", "claim_id": "c"}


class ContextTest(unittest.TestCase):
    def test_recorded_step_is_reused_without_running(self):
        ctx = Context(FakeClient([{"state": "completed", "result": {"x": 1}}]), IDENTITY, {})
        self.assertEqual(ctx.step("plan", "billable", lambda: self.fail("ran again")), {"x": 1})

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


class PlacementTest(unittest.TestCase):
    def test_labels_and_instance_go_with_discovery_and_claims(self):
        client = FakeClient([
            {"attempts": [{"workflow_id": "w", "attempt_id": "a"}], "scan_complete": True},
            {"error": "taken"},
        ])
        worker = Worker(client, {("op", "1"): lambda c: None}, name="w-1", labels={"gpu": "a100"})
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


if __name__ == "__main__":
    unittest.main()
