# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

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
from loom_worker import Client, LoomError, Worker  # noqa: E402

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
        # Monotonic: a machine that sleeps mid-test does not use up the wait.
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self.worker.run_once()
            run = self.app.get(f"/v1/runs/{run_id}")
            if run["status"] == status:
                return run
            time.sleep(0.1)
        self.fail(f"run stayed {run['status']}, expected {status}: {attempts(run)}")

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

    def test_the_run_client_drives_runs_end_to_end(self):
        tag, cmd = f"client-{uuid.uuid4().hex[:6]}", f"client-{uuid.uuid4().hex[:8]}"
        input = {"mode": "wait", "log": self.log}
        run_id = self.app.submit(cmd, "research", "1", input, tags=[tag])
        self.assertEqual(self.app.submit(cmd, "research", "1", input, tags=[tag]), run_id)
        deadline = time.time() + 10
        run = self.app.get_run(run_id)
        while run["steps"][0]["status"] != "waiting_signal" and time.time() < deadline:
            self.worker.run_once()
            run = self.app.get_run(run_id)
        # No revision named: the client reads the current one.
        self.app.signal(run_id, "agent", "approved", {"by": "client"}, "approve")
        self.run_until(run_id, "completed", timeout=20)
        done = self.app.wait_for(run_id, timeout=5)
        self.assertEqual(done["steps"][0]["output"], {"signalled": True, "value": {"by": "client"}})
        self.assertIn("workflow_submitted", [e["type"] for e in self.app.events(run_id)["events"]])
        self.assertTrue(any(e["key"] == "approval" for e in self.app.journal(run_id, "agent")["entries"]))
        self.assertEqual([r["workflow_id"] for r in self.app.list_runs(tag=tag)["workflows"]], [run_id])

        again = self.app.replay(run_id, cmd + "-again")["workflow_id"]
        self.app.cancel(again, "stop", "not needed")
        self.assertEqual(self.app.wait_for(again, timeout=10)["status"], "cancelled")

        results = self.app.submit_many([
            {"command_id": cmd + "-later", "workflow": "research", "version": "1", "input": input,
             "delay_ms": 600_000},
            {"command_id": cmd + "-unknown", "workflow": "missing", "version": "1", "input": {}}])
        self.assertEqual([r["status"] for r in results], ["accepted", "rejected"])
        later = results[0]["workflow_id"]
        self.assertEqual(self.app.get_run(later)["status"], "held")
        self.app.cancel(later, "stop-later", "done")
        with self.assertRaises(TimeoutError):
            self.app.wait_for(later, statuses=("completed",), timeout=0.3)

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

    def test_a_definition_built_in_code_is_checked_by_the_server(self):
        from loom_worker.definitions import Workflow
        research = Workflow("research-code", "1").operation("agent", "agent.research", "1")
        report = research.validate(self.app)
        self.assertEqual((report["valid"], report["diagnostics"]), (True, []))
        missing = Workflow("research-code", "1").operation("agent", "agent.unknown", "1").validate(self.app)
        self.assertFalse(missing["valid"])
        self.assertEqual(missing["diagnostics"][0]["path"], "/steps/0/operation")

    def test_schedules_and_event_triggers_are_managed_from_the_client(self):
        sid = f"py-sched-{uuid.uuid4().hex[:8]}"
        # A day ahead and paused: only the trigger below starts a run (on the push
        # workflow, which no worker in these tests claims).
        later = int(time.time() * 1000) + 86_400_000
        self.app.create_schedule(sid, "push_py", "1", f"{sid}-create", {"mode": "ok", "id": sid},
                                 interval_ms=3_600_000, start_at_unix_ms=later, enabled=False)
        self.assertEqual(self.app.create_schedule(sid, "push_py", "1", f"{sid}-create", {"mode": "ok", "id": sid},
                                                  interval_ms=3_600_000, start_at_unix_ms=later,
                                                  enabled=False)["revision"], 1)
        self.assertEqual(self.app.schedule(sid)["enabled"], False)
        self.assertEqual(self.app.set_schedule(sid, True, "go", f"{sid}-on")["enabled"], True)
        self.app.trigger_schedule(sid, "now", f"{sid}-now")
        self.assertEqual(self.app.schedule_result(f"{sid}-now")["operation"], "trigger_schedule")
        deadline = time.monotonic() + 10
        while not self.app.schedule_history(sid)["occurrences"] and time.monotonic() < deadline:
            time.sleep(0.1)
        self.assertTrue(self.app.schedule_history(sid)["occurrences"])
        self.assertIn(sid, [s["schedule_id"] for s in self.app.schedules(limit=100)["schedules"]])
        self.assertIn("entries", self.app.scheduled_runs(limit=10))
        self.assertEqual(self.app.set_schedule(sid, False, "stop", f"{sid}-off")["enabled"], False)

        tid = f"py-trigger-{uuid.uuid4().hex[:8]}"
        self.app.create_event_trigger(tid, "test.paid", "push_py", "1", f"{tid}-create", {"mode": "ok", "id": tid},
                                      match=[{"path": ["amount"], "gte": 100}])
        self.assertIn(tid, [t["trigger_id"] for t in self.app.event_triggers()["event_triggers"]])
        self.assertEqual(self.app.set_event_trigger(tid, False, "stop", f"{tid}-off")["enabled"], False)
        self.assertEqual(self.app.event_trigger(tid)["enabled"], False)

    def test_map_and_fan_out_run_once_across_attempts(self):
        run_id = self.submit("map")
        done = self.run_until(run_id, "completed", timeout=30)
        self.assertEqual(done["steps"][0]["output"]["first"], [10, 20, 30, 40])
        self.assertEqual(done["steps"][0]["output"]["again"], [10, 20, 30, 40])
        self.assertEqual(done["steps"][0]["output"]["kids"], [{"leaf": {"echo": 1}}, {"leaf": {"echo": 2}}])
        looks = [c for c in self.calls() if c.startswith("look/")]
        self.assertEqual(sorted(looks), ["look/1", "look/2", "look/3", "look/4"])

    def test_large_payloads_are_offloaded_to_the_blob_store(self):
        from agent_handlers import HANDLERS
        from loom_worker import FileBlobStore, OffloadingCodec, Worker, is_offloaded
        codec = OffloadingCodec(FileBlobStore(tempfile.mkdtemp(prefix="loom-blobs-")), threshold_bytes=1024)
        app = Client(os.environ["LOOM_URL"], "app", codec=codec)
        worker = Worker(Client(os.environ["LOOM_URL"], "worker"), HANDLERS, codec=codec)
        doc = "lorem ipsum " * 25_000
        run_id = app.submit(f"big-{uuid.uuid4().hex[:8]}", "research", "1", {"mode": "big", "doc": doc, "log": self.log})
        deadline = time.time() + 20
        while self.app.get_run(run_id)["status"] != "completed" and time.time() < deadline:
            worker.run_once()
        self.assertEqual(app.get_run(run_id)["steps"][0]["output"], {"length": len(doc), "doc": doc.upper()})
        # Loom holds references only: its run, journal and the submitted input.
        raw = self.app.get_run(run_id)
        self.assertTrue(is_offloaded(raw["steps"][0]["output"]))
        entry = self.app.journal(run_id, "agent")["entries"][0]
        self.assertTrue(is_offloaded(entry["result"]))

    def test_a_recorded_run_is_replayed_against_changed_code(self):
        from agent_handlers import research
        from loom_worker import replay, StepError  # noqa: F401
        run_id = self.submit("replay")
        self.run_until(run_id, "completed", timeout=20)
        with open(self.log) as log:
            before = log.read()
        same = replay(self.app, run_id, "agent", research)
        self.assertEqual((same["status"], same["completed"], same["requested"]), ("ok", True, ["search", "charge"]))
        self.assertEqual(same["result"]["charge"], {"called": "charge"})

        def changed(ctx):
            ctx.step("search", "read_only", lambda: 1, input={"q": "café ☕", "limit": 3})
            return None
        report = replay(self.app, run_id, "agent", changed)
        self.assertEqual(report["status"], "diverged")
        self.assertEqual(report["divergences"][0]["key"], "search")
        self.assertEqual(report["divergences"][0]["reason"], "input_changed")

        def dropped(ctx):
            ctx.step("search", "read_only", lambda: 1,
                     input={"q": "café ☕", "limit": 2.5, "filters": {"z": [1, None, True], "a": {}}})
            return "short"
        report = replay(self.app, run_id, "agent", dropped)
        self.assertEqual((report["status"], report["divergences"][0]["reason"]), ("diverged", "not_requested"))
        with open(self.log) as log:
            self.assertEqual(log.read(), before)

    def test_a_call_retries_by_its_own_policy(self):
        run_id = self.submit("retry")
        done = self.run_until(run_id, "completed", timeout=30)
        self.assertEqual(done["steps"][0]["output"], {"quick": "quick", "slow": "slow"})
        with open(self.log) as log:
            calls = [line.split()[0] for line in log if line.split()[0] in ("quick", "slow")]
        self.assertEqual((calls.count("quick"), calls.count("slow")), (3, 2))
        entries = {e["key"]: e for e in self.app.journal(run_id, "agent")["entries"]}
        self.assertEqual((entries["quick"]["tries"], entries["slow"]["tries"]), (2, 1))
        self.assertEqual(entries["slow#retry"]["kind"], "retry")

    def test_a_question_is_answered_by_a_person(self):
        run_id = self.submit("question")
        run = self.run_until(run_id, "running", timeout=10)
        deadline = time.time() + 10
        while not run.get("questions") and time.time() < deadline:
            self.worker.run_once()
            run = self.app.get_run(run_id)
        self.assertEqual(run["questions"][0]["question"], {"amount": 120})
        with self.assertRaises(LoomError) as refused:
            self.app.answer(run_id, "agent", {}, "bad")
        self.assertEqual(refused.exception.code, "answer_schema_mismatch")
        self.app.answer(run_id, "agent", {"approved": True}, "yes", key="refund")
        done = self.run_until(run_id, "completed", timeout=20)
        self.assertEqual(done["steps"][0]["output"], {"answered": True, "answer": {"approved": True}})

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

    def test_request_sent_before_the_step_waits_is_queued_for_its_wait(self):
        run_id = self.submit("ask")
        outcome = {}

        def ask():
            try:
                outcome["answer"] = self.app.send_request(run_id, "agent", "question", {"q": "early"},
                                                          request_id=f"early-{uuid.uuid4().hex[:8]}",
                                                          timeout_ms=20000)
            except Exception as error:  # reported by the assertion below
                outcome["error"] = error

        # No worker has run the step yet: the request waits in the step's queue.
        asking = threading.Thread(target=ask, daemon=True)
        asking.start()
        time.sleep(0.3)
        stop = threading.Event()
        background = threading.Thread(target=self.worker.run, args=(stop, 0.05), daemon=True)
        background.start()
        try:
            asking.join(timeout=25)
            self.assertEqual(outcome, {"answer": {"answer": "EARLY"}})
        finally:
            stop.set()
            background.join(timeout=5)

    def test_message_with_start_starts_the_keys_run_and_then_messages_it(self):
        key = f"py-chat-{uuid.uuid4().hex[:8]}"
        first = self.app.message_with_start(key, "research", "1", {"mode": "chat", "log": self.log}, "a", "hello")
        again = self.app.message_with_start(key, "research", "1", {"mode": "chat", "log": self.log}, "b", "again")
        self.assertEqual((first["started"], again["started"], again["workflow_id"], again["sequence"]),
                         (True, False, first["workflow_id"], 2))
        run = self.run_until(first["workflow_id"], "completed")
        self.assertEqual(run["steps"][0]["output"], {"heard": ["hello", "again"]})

    def test_a_query_is_answered_by_the_running_step(self):
        run_id = self.submit("progress")
        def work():  # until the attempt is claimed and handled
            for _ in range(100):
                if self.worker.run_once() > 0:
                    return
                time.sleep(0.1)

        worker = threading.Thread(target=work, daemon=True)
        worker.start()
        deadline, answer = time.time() + 30, None
        while time.time() < deadline and answer is None:
            try:
                answer = self.app.query(run_id, "progress", {"q": 1}, timeout_ms=3000)
            except LoomError as err:
                if err.code != "query_unavailable":
                    raise
                time.sleep(0.2)
        self.assertEqual(answer["echo"], {"q": 1})
        with self.assertRaises(LoomError) as unknown:
            self.app.query(run_id, "nope", timeout_ms=3000)
        self.assertEqual(unknown.exception.code, "unknown_query")
        self.app.send_message(run_id, "stop", True)
        worker.join(timeout=30)
        # The run settles just after the worker reports, so wait for it.
        self.assertEqual(self.run_until(run_id, "completed")["status"], "completed")

    def test_a_waiting_worker_gets_new_work_at_once(self):
        result = {}
        def work():
            result["handled"] = self.worker.run_once(wait_ms=5000)
            result["returned"] = time.monotonic()
        waiting = threading.Thread(target=work, daemon=True)
        waiting.start()
        time.sleep(0.3)
        submitted = time.monotonic()
        run_id = self.submit("final")
        waiting.join(timeout=10)
        self.assertEqual(result["handled"], 1)
        # Woken when the attempt was queued, well before the one-second recheck.
        self.assertLess(result["returned"] - submitted, 0.9)
        self.run_until(run_id, "failed", timeout=20)

    def test_non_retryable_failure_is_final(self):
        run_id = self.submit("final")
        run = self.run_until(run_id, "failed", timeout=20)
        self.assertEqual(len(run["steps"][0]["attempts"]), 1)



def attempts(run):
    """Each step's attempts in short: number, status, output and retry, for failure messages."""
    return [(step["id"], step["status"], [(a.get("number"), a.get("status"), a.get("output"), a.get("retry"))
                                          for a in step.get("attempts", [])]) for step in run.get("steps", [])]


PUSH_PORT = os.environ.get("LOOM_PUSH_PY_PORT")


@unittest.skipUnless(URL and PUSH_PORT, "LOOM_URL or LOOM_PUSH_PY_PORT is not set")
class PushIntegrationTest(unittest.TestCase):
    """Loom invokes a Python push function (no polling worker) on LOOM_PUSH_PY_PORT."""

    calls = {}

    @classmethod
    def setUpClass(cls):
        from socketserver import ThreadingMixIn
        from wsgiref.simple_server import WSGIRequestHandler, WSGIServer, make_server

        from loom_worker import PushHandler

        def agent(ctx):
            run = ctx.workflow_input["id"]

            def paid():
                cls.calls[run] = cls.calls.get(run, 0) + 1
                return {"answer": 42}

            answer = ctx.step("call", "billable", paid)
            if ctx.workflow_input["mode"] == "lose" and ctx.generation == 1:
                raise RuntimeError("function lost after the paid call")
            return {**answer, "generation": ctx.generation}

        class Quiet(WSGIRequestHandler):
            def log_message(self, *args):
                pass

        class Threaded(ThreadingMixIn, WSGIServer):
            daemon_threads = True

        handler = PushHandler(os.environ["LOOM_PUSH_SECRET"], {("push.py", "1"): agent})
        cls.server = make_server("127.0.0.1", int(PUSH_PORT), handler.wsgi, server_class=Threaded,
                                 handler_class=Quiet)
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        cls.app = Client(URL, "app")

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()

    def push_run(self, mode):
        run_id = f"py-push-{mode}-{uuid.uuid4().hex[:8]}"
        reply = self.app.post("/v1/runs", {"command_id": run_id, "workflow": "push_py", "version": "1",
                                           "host_run_id": run_id, "input": {"mode": mode, "id": run_id}})
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            run = self.app.get(f"/v1/runs/{reply['workflow_id']}")
            if run["status"] == "completed":
                return run_id, run
            time.sleep(0.1)
        self.fail(f"push run stayed {run['status']}: {attempts(run)}")

    def test_loom_invokes_the_function(self):
        run_id, run = self.push_run("ok")
        self.assertEqual(run["steps"][0]["output"], {"answer": 42, "generation": 1})
        self.assertEqual(self.calls[run_id], 1)

    def test_a_lost_invocation_is_replaced_without_repeating_the_paid_call(self):
        run_id, run = self.push_run("lose")
        self.assertEqual(run["steps"][0]["output"], {"answer": 42, "generation": 2})
        self.assertEqual(self.calls[run_id], 1)
        attempts = sorted(run["steps"][0]["attempts"], key=lambda a: a["number"])
        self.assertEqual((len(attempts), attempts[0]["retry"]["reason"]), (2, "worker_lost"))


if __name__ == "__main__":
    unittest.main()
