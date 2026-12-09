# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""The test kit against a dev server (LOOM_DEV_URL; scripts/check_python_worker.py
starts one on scripts/fixtures/test_kit)."""

import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "src"))

from loom_worker import StepError  # noqa: E402
from loom_worker.testing import TestEnv  # noqa: E402

DAY = 86_400_000


def agent(ctx):
    """One handler, several behaviours chosen by the run's input."""
    mode = ctx.workflow_input["mode"]
    if mode == "sleepy":
        found = ctx.step("search", "read_only", lambda: {"hits": 1})
        ctx.sleep("cool-down", 3 * DAY)
        return {"found": found, "sent": ctx.step("send", "idempotent_mutation", lambda: "sent")}
    if mode == "ask":
        answered, answer = ctx.ask("refund", {"amount": 120}, answer_schema={"type": "object"})
        return {"answered": answered, "answer": answer}
    if mode == "charge":
        return {"charge": ctx.step("charge", "idempotent_mutation", lambda key: f"charged:{key}")}
    if mode == "retry":
        try:
            return {"value": ctx.step("flaky", "read_only", lambda: "live",
                                      retry={"max_attempts": 3, "initial_delay_ms": 60_000}, wait_ms=0)}
        except StepError as error:
            return {"gave_up": error.result["reason"]}
    raise ValueError(mode)


HANDLERS = {("kit.agent", "1"): agent}


class KitDefinitionTest(unittest.TestCase):
    def test_the_dev_server_fixture_is_what_the_builder_writes(self):
        import json
        from loom_worker.definitions import Workflow
        kit = Workflow("kit", "1", description="One journaled agent step, for the JavaScript and Python test kit tests.",
                       limits={"max_steps": 2, "max_attempts": 3, "max_duration_ms": 604_800_000})
        kit.operation("agent", "kit.agent", "1")
        fixture = os.path.join(os.path.dirname(__file__), "..", "..", "..", "scripts", "fixtures", "test_kit", "kit.json")
        with open(fixture) as source:
            self.assertEqual(kit.to_dict(), json.load(source))


@unittest.skipUnless(os.environ.get("LOOM_DEV_URL"), "LOOM_DEV_URL is not set")
class TestKitTest(unittest.TestCase):
    def setUp(self):
        self.env = TestEnv()

    def test_a_run_that_sleeps_for_days_finishes_at_once(self):
        run = self.env.run("kit", "1", {"mode": "sleepy"}, HANDLERS, timeout=20)
        self.assertEqual(run.status, "completed")
        self.assertEqual(run.output, {"found": {"hits": 1}, "sent": "sent"})
        # The sleep ended the first attempt; the search was replayed, not run again.
        self.assertEqual(run.ran, {"search": 1, "send": 1})

    def test_mocks_replace_calls_and_are_journaled(self):
        run = self.env.run("kit", "1", {"mode": "sleepy"}, HANDLERS,
                           mocks={"search": {"hits": 9}, "send": lambda: "mocked"})
        self.assertEqual(run.output, {"found": {"hits": 9}, "sent": "mocked"})
        self.assertEqual(run.ran, {"search": 0, "send": 0})
        entries = {e["key"]: e for e in run.journal("agent")}
        self.assertEqual(entries["search"]["result"], {"hits": 9})

    def test_a_run_waiting_for_an_answer_is_returned_and_resumed(self):
        run = self.env.run("kit", "1", {"mode": "ask"}, HANDLERS)
        self.assertEqual(run.status, "waiting")
        self.assertEqual(run.questions[0]["question"], {"amount": 120})
        # Waiting for a person: time is not skipped, so the question stays open.
        self.assertEqual(run.resume().status, "waiting")
        run.answer("agent", {"approved": True}).resume()
        self.assertEqual((run.status, run.output), ("completed", {"answered": True, "answer": {"approved": True}}))

    def test_a_crash_after_the_call_runs_it_again_with_the_same_key(self):
        self.env.inject_fault({"kind": "crash", "key": "charge", "at": "after_call"})
        run = self.env.run("kit", "1", {"mode": "charge"}, HANDLERS)
        self.assertEqual(run.status, "completed")
        self.assertEqual(run.ran["charge"], 2)
        self.assertTrue(run.output["charge"].startswith("charged:"))

    def test_a_mock_that_raises_drives_the_call_retry_policy(self):
        failures = iter([ConnectionError("down"), ConnectionError("down")])

        def flaky():
            error = next(failures, None)
            if error:
                raise error
            return "recovered"
        run = self.env.run("kit", "1", {"mode": "retry"}, HANDLERS, mocks={"flaky": flaky})
        self.assertEqual(run.output, {"value": "recovered"})
        self.assertEqual({e["key"]: e.get("tries") for e in run.journal("agent")}["flaky"], 2)
        gave_up = self.env.run("kit", "1", {"mode": "retry"}, HANDLERS, mocks={"flaky": ConnectionError("down")})
        self.assertEqual(gave_up.output, {"gave_up": "retries_exhausted"})


if __name__ == "__main__":
    unittest.main()
