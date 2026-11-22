"""End-to-end tests against a running Loom host (set LOOM_URL; see scripts/check_python_worker.py)."""

import os
import subprocess
import threading
import sys
import tempfile
import time
import unittest
import uuid

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "src"))
sys.path.insert(0, os.path.dirname(__file__))

from agent_handlers import CRASH_EXIT, HANDLERS  # noqa: E402
from loom_worker import Client, Worker  # noqa: E402

URL = os.environ.get("LOOM_URL")


@unittest.skipUnless(URL, "LOOM_URL is not set")
class IntegrationTest(unittest.TestCase):
    def setUp(self):
        self.app = Client(URL, "app")
        self.worker = Worker(Client(URL, "worker"), HANDLERS, name=f"py-{uuid.uuid4().hex[:6]}")
        fd, self.log = tempfile.mkstemp(prefix="loom-calls-")
        os.close(fd)

    def tearDown(self):
        os.unlink(self.log)

    def submit(self, mode):
        run_id = f"{mode}-{uuid.uuid4().hex[:8]}"
        reply = self.app.post("/v1/runs", {"command_id": run_id, "workflow": "research", "version": "1",
                                           "host_run_id": run_id, "input": {"mode": mode, "log": self.log}})
        return reply["workflow_id"]

    def run_until(self, run_id, status, timeout=60):
        deadline = time.time() + timeout
        while time.time() < deadline:
            self.worker.run_once()
            run = self.app.get(f"/v1/runs/{run_id}")
            if run["status"] == status:
                return run
            time.sleep(0.1)
        self.fail(f"run stayed {run['status']}, expected {status}")

    def calls(self):
        with open(self.log) as log:
            return [line.split()[0] for line in log if line.strip()]

    def test_killed_worker_is_replaced_and_no_call_is_repeated(self):
        """Release demo: the process dies after three calls; a new worker finishes the run."""
        run_id = self.submit("kill")
        env = {**os.environ, "PYTHONPATH": ""}
        doomed = subprocess.run([sys.executable, os.path.join(os.path.dirname(__file__), "crashing_worker.py")],
                                env=env, timeout=60)
        self.assertEqual(doomed.returncode, CRASH_EXIT)
        self.assertEqual(self.calls(), ["plan", "search/0", "search/1"])

        # Loom notices the lapsed lease (at most 30 s) and starts attempt 2.
        run = self.run_until(run_id, "completed", timeout=75)
        self.assertEqual(sorted(self.calls()), sorted(["plan", "search/0", "search/1", "answer"]))
        attempts = sorted(run["steps"][0]["attempts"], key=lambda a: a["number"])
        self.assertEqual(attempts[0]["retry"]["reason"], "worker_lost")
        self.assertEqual(attempts[-1]["status"], "completed")
        self.assertEqual(run["steps"][0]["output"]["plan"], {"called": "plan"})

    def test_handler_exception_recovers_immediately(self):
        run_id = self.submit("raise")
        started = time.time()
        self.run_until(run_id, "completed", timeout=20)
        self.assertLess(time.time() - started, 15)
        self.assertEqual(sorted(self.calls()), sorted(["plan", "search/0", "search/1", "answer"]))

    def test_sleep_frees_the_worker_and_resumes(self):
        run_id = self.submit("sleep")
        run = self.run_until(run_id, "completed", timeout=20)
        self.assertEqual(self.calls(), ["before", "after"])
        statuses = [a["status"] for a in sorted(run["steps"][0]["attempts"], key=lambda a: a["number"])]
        self.assertEqual(statuses, ["yielded", "completed"])

    def test_wait_resumes_with_the_signal_value(self):
        run_id = self.submit("wait")
        run = self.run_until(run_id, "running", timeout=10)
        deadline = time.time() + 10
        while run["steps"][0]["status"] != "waiting_signal" and time.time() < deadline:
            self.worker.run_once()
            run = self.app.get(f"/v1/runs/{run_id}")
        self.assertEqual(run["steps"][0]["yield"]["signal_name"], "approved")
        self.app.post(f"/v1/runs/{run_id}/signals", {"command_id": "approve", "expected_revision": run["revision"],
                                                      "step_id": "agent", "signal_name": "approved",
                                                      "value": {"by": "reviewer"}})
        done = self.run_until(run_id, "completed", timeout=20)
        self.assertEqual(done["steps"][0]["output"], {"signalled": True, "value": {"by": "reviewer"}})

    def test_spawn_and_join_children(self):
        run_id = self.submit("spawn")
        run = self.run_until(run_id, "completed", timeout=30)
        output = run["steps"][0]["output"]
        self.assertEqual(output["leaf/1"], {"leaf": {"echo": 1}})
        self.assertEqual(output["leaf/2"], {"leaf": {"echo": 2}})

    def test_stream_is_ordered_and_ends_with_the_run(self):
        run_id = self.submit("stream")
        self.run_until(run_id, "completed", timeout=20)
        entries = list(self.app.follow(run_id, wait_ms=0))
        self.assertEqual([e["data"]["text"] for e in entries], ["Hel", "lo", "!"])
        self.assertEqual([e["sequence"] for e in entries], [1, 2, 3])
        self.assertEqual(list(self.app.follow(run_id, after=2, wait_ms=0))[0]["data"]["text"], "!")

    def test_request_gets_the_step_response(self):
        run_id = self.submit("ask")
        deadline = time.time() + 10
        while time.time() < deadline:
            self.worker.run_once()
            run = self.app.get(f"/v1/runs/{run_id}")
            if run["steps"][0]["status"] == "waiting_signal":
                break
        stop = threading.Event()
        background = threading.Thread(target=self.worker.run, args=(stop, 0.05), daemon=True)
        background.start()
        try:
            answer = self.app.send_request(run_id, "agent", "question", {"q": "hi"}, request_id="r1",
                                           timeout_ms=15000)
            self.assertEqual(answer, {"answer": "HI"})
            self.assertEqual(self.app.send_request(run_id, "agent", "question", {"q": "hi"}, request_id="r1"),
                             {"answer": "HI"})
        finally:
            stop.set()
            background.join(timeout=5)

    def test_non_retryable_failure_is_final(self):
        run_id = self.submit("final")
        run = self.run_until(run_id, "failed", timeout=20)
        self.assertEqual(len(run["steps"][0]["attempts"]), 1)


if __name__ == "__main__":
    unittest.main()
