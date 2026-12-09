# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""A test kit for workers: run a workflow against a local Loom dev server with the
handlers under test, in this process, and inspect what happened.

    from loom_worker.testing import TestEnv

    env = TestEnv()                      # LOOM_DEV_URL, or http://127.0.0.1:7070
    run = env.run("research", "1", {"topic": "loom"}, {("agent.research", "1"): research},
                  mocks={"search": {"hits": 3}})
    assert run.status == "completed"
    assert run.ran["search"] == 0        # mocked: the handler's call did not run

The dev server (``mix loom.serve --workflows DIR``) is the real engine on memory
storage with a virtual clock, so journaling, replay, retries, pauses and faults
behave as in production. ``run`` drives the run until it finishes or waits for
someone: it works every attempt the handlers can take and skips the virtual clock
over sleeps, backoffs and timeouts, so a run that sleeps for a week takes
milliseconds. A run waiting for a signal, an answer or an approval is returned
with ``status == "waiting"``; act on it (``signal``, ``answer``, ``approve``) and
call ``run.resume()``.
"""

import os
import time
import uuid
from typing import Any, Callable, Dict, Optional, Tuple

from .client import Client, LoomError
from .context import Context
from .worker import Hooks, Worker

FINISHED = ("completed", "failed", "cancelled", "rejected")
# A run in one of these, or with a step waiting on someone, waits for a person or
# another system: driving it further changes nothing until someone acts.
HALTED = ("paused", "suspended", "held", "waiting_for_approval")


class TestEnv:
    """A connection to a dev server: the application client (``client``), a worker
    credential for the handlers, and the server's clock and faults."""

    __test__ = False  # not a pytest test class

    def __init__(self, url: Optional[str] = None, token: str = "dev", worker_token: str = "dev-worker",
                 codec: Any = None):
        self.url = url or os.environ.get("LOOM_DEV_URL") or "http://127.0.0.1:7070"
        self.codec = codec
        self.client = Client(self.url, token, codec=codec)
        self._worker_client = Client(self.url, worker_token)

    def run(self, workflow: str, version: str, input: Any = None,
            handlers: Optional[Dict[Tuple[str, str], Callable[[Context], Any]]] = None,
            mocks: Optional[Dict[str, Any]] = None, timeout: float = 30.0, **options: Any) -> "TestRun":
        """Submit a run and drive it (see the module documentation). ``mocks`` maps
        journaled call keys to what the call returns instead of running: a value,
        a function called each time the call would run (it may raise to fail the
        call, or return different values), or an exception to raise. Mocked calls
        are journaled like real ones. ``options`` are ``Client.submit`` options."""
        command_id = f"test-{uuid.uuid4().hex}"
        run = TestRun(self, self.client.submit(command_id, workflow, version, input, **options),
                      handlers or {}, mocks or {})
        return run.resume(timeout)

    def advance_time(self, ms: int) -> Any:
        """Move the server's virtual clock forward by ``ms``."""
        return self.client.advance_time(ms)

    def inject_fault(self, fault: Dict[str, Any]) -> Any:
        """Inject a fault, e.g. ``{"kind": "crash", "key": "charge", "at": "after_call"}``
        (docs/testing-failures.md). It fires on the next matching attempt."""
        return self.client.inject_fault(fault)

    def clear_faults(self) -> Any:
        return self.client.clear_faults()


class TestRun:
    """A run under test: its ``workflow_id``, latest ``snapshot``, ``status``
    (``"waiting"`` while it waits for someone), ``output`` and ``ran``, how many
    times each journaled call's code really ran (mocked calls: 0)."""

    __test__ = False

    def __init__(self, env: TestEnv, workflow_id: str, handlers: Dict, mocks: Dict[str, Any]):
        self.env = env
        self.workflow_id = workflow_id
        self.mocks = mocks
        self.ran: Dict[str, int] = {}
        self.snapshot: Dict[str, Any] = {}
        self._time = True
        self._worker = Worker(env._worker_client, handlers, name=f"test-{uuid.uuid4().hex[:8]}",
                              codec=env.codec, hooks=Hooks(middleware=[self._mocked]))

    @property
    def status(self) -> str:
        status = self.snapshot.get("status")
        return status if status in FINISHED else "waiting" if self.waiting else status

    @property
    def waiting(self) -> bool:
        """Active, with nothing left to run until someone acts."""
        return self.snapshot.get("status") not in FINISHED and getattr(self, "_settled", False)

    @property
    def output(self) -> Any:
        """The run's output: the output of its last finished step, keyed by step when several."""
        steps = self.snapshot.get("steps", [])
        done = [s for s in steps if s.get("status") == "completed"]
        if len(steps) == 1:
            return steps[0].get("output")
        return {s["id"]: s.get("output") for s in done}

    def step(self, step_id: str) -> Dict[str, Any]:
        """One step of the latest snapshot."""
        return next(s for s in self.snapshot["steps"] if s["id"] == step_id)

    @property
    def questions(self) -> list:
        return self.snapshot.get("questions", [])

    def journal(self, step_id: str) -> list:
        """The step's journal entries: key, kind, status, result, tries, ..."""
        return self.env.client.journal(self.workflow_id, step_id)["entries"]

    def events(self) -> list:
        return self.env.client.events(self.workflow_id, limit=100)["events"]

    def signal(self, step_id: str, name: str, value: Any = None) -> "TestRun":
        self.env.client.signal(self.workflow_id, step_id, name, value, f"test-{uuid.uuid4().hex}")
        return self

    def answer(self, step_id: str, answer: Any, key: Optional[str] = None) -> "TestRun":
        """Answer the question the step asked (``ctx.ask``)."""
        self.env.client.answer(self.workflow_id, step_id, answer, f"test-{uuid.uuid4().hex}", key=key)
        return self

    def resume(self, timeout: float = 30.0) -> "TestRun":
        """Drive the run until it finishes or waits for someone; raises TimeoutError."""
        deadline = time.monotonic() + timeout
        idle = 0
        self._settled = False
        while time.monotonic() < deadline:
            handled = self._work()
            self.snapshot = self.env.client.get_run(self.workflow_id)
            if self.snapshot["status"] in FINISHED:
                return self
            if handled or self._skip():
                idle = 0
                continue
            # Nothing to run and no timer due: once the run stays waiting on
            # someone for a moment, hand it back to the test.
            idle += 1
            if idle >= 5 and self._halted():
                self._settled = True
                return self
            time.sleep(0.02)
        raise TimeoutError(f"run {self.workflow_id} still {self.snapshot.get('status')} after {timeout}s")

    def _halted(self) -> bool:
        if self.snapshot.get("status") in HALTED:
            return True
        return any(str(s.get("status", "")).startswith("waiting") for s in self.snapshot.get("steps", []))

    def _work(self) -> int:
        """Run the attempts of this run and of the child runs it started, and no
        other run's (tests may share a dev server)."""
        handled, mine = 0, None
        for item in list(self._worker.discover()):
            if item["workflow_id"] != self.workflow_id:
                mine = mine if mine is not None else self._children()
                if item["workflow_id"] not in mine:
                    continue
            if self._worker.handle(item):
                handled += 1
        return handled

    def _children(self) -> set:
        """Runs this run started (spawns, children and continue-as-new), from its journals."""
        found, queue = set(), [self.workflow_id]
        while queue:
            run_id = queue.pop()
            try:
                steps = self.env.client.get_run(run_id).get("steps", [])
                for step in steps:
                    for entry in self.env.client.journal(run_id, step["id"]).get("entries", []):
                        child = entry.get("result")
                        if entry.get("kind") in ("spawn", "continue") and isinstance(child, dict):
                            child_id = child.get("workflow_id") or child.get("continued_as")
                            if child_id and child_id not in found:
                                found.add(child_id)
                                queue.append(child_id)
            except LoomError:
                continue
        return found

    def _skip(self) -> bool:
        """Jump the dev server's clock to its next timer; False when there is none
        (or the server has a real clock)."""
        if not self._time:
            return False
        try:
            return bool(self.env.client.skip_time(self.workflow_id).get("skipped"))
        except LoomError:
            self._time = False
            return False

    # Middleware: count real call executions and run mocks instead of the code.
    def _mocked(self, ctx: Context, nxt: Callable[[], Any]) -> Any:
        step, step_async = ctx.step, ctx.step_async

        def wrap(key: str, fn: Callable[..., Any]) -> Callable[..., Any]:
            if key in self.mocks:
                mock = self.mocks[key]

                def mocked(*_args: Any) -> Any:
                    if isinstance(mock, BaseException):
                        raise mock
                    return mock() if callable(mock) else mock
                return mocked

            def counted(*args: Any) -> Any:
                self.ran[key] = self.ran.get(key, 0) + 1
                return fn(*args)
            return counted

        def mocked_step(key: str, effect: str, fn: Callable[..., Any], **kw: Any) -> Any:
            self.ran.setdefault(key, 0)
            return step(key, effect, _arity(fn, wrap(key, fn)), **kw)

        async def mocked_step_async(key: str, effect: str, fn: Callable[..., Any], **kw: Any) -> Any:
            self.ran.setdefault(key, 0)
            wrapped = wrap(key, fn)
            if key in self.mocks:
                async def call(*args: Any) -> Any:
                    return wrapped(*args)
            else:
                async def call(*args: Any) -> Any:
                    return await wrapped(*args)
            return await step_async(key, effect, _arity(fn, call), **kw)

        ctx.step, ctx.step_async = mocked_step, mocked_step_async
        return nxt()


def _arity(original: Callable[..., Any], wrapped: Callable[..., Any]) -> Callable[..., Any]:
    """Keep whether the call takes the idempotency key, as ``ctx.step`` decides by arity."""
    from .context import _takes_argument
    if _takes_argument(original):
        return lambda key: wrapped(key)
    return lambda: wrapped()
