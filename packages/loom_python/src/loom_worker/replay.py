# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Replay checking: run a handler's current code against a recorded step of a
real run, with no effects, before deploying a change to it.

Every journal request the code makes (``ctx.step``, sleeps, waits, asks, spawns,
patch markers) is answered from what the run recorded, normalized and digested
by Loom as a real attempt's request would be. Nothing runs for real and nothing
is written. See docs/worker-versioning.md#checking-a-change-against-recorded-runs.
"""

import asyncio
import inspect
import traceback
import urllib.parse
from typing import Any, Callable, Dict, List

from .context import ContinueAsNew, Context, Failed

_IDENTITY = ("workflow_id", "attempt_id", "claim_id")


class _Stop(BaseException):
    """Ends the handler where the recording ends or diverges."""

    def __init__(self, answer: Dict[str, Any]):
        super().__init__(answer.get("reason"))
        self.answer = answer


class _ReplayClient:
    """Stands in for Loom inside the replayed attempt: journal requests go to the
    run's replay check; stream and metadata writes are dropped."""

    def __init__(self, client: Any, check: str):
        self._client = client
        self._check = check
        self.requested: List[str] = []

    def post(self, path: str, body: Dict[str, Any], timeout: Any = None) -> Any:
        if path == "/v1/worker/journal_begin":
            request = {k: v for k, v in body.items() if k not in _IDENTITY}
            answer = self._client.post(self._check, {"requested": list(self.requested), "request": request})
            if answer.get("state") == "stop":
                raise _Stop(answer)
            self.requested.append(request["key"])
            return answer
        if path == "/v1/worker/stream_emit":
            return {"sequence": 0}
        if path == "/v1/worker/metadata":
            return {"metadata": {}}
        raise _Stop({"state": "stop", "reason": "diverged",
                     "divergence": {"key": body.get("key"), "reason": "unexpected_" + path.rsplit("/", 1)[-1],
                                    "recorded": {}}})


def replay(client: Any, run_id: str, step_id: str, handler: Callable[[Context], Any], codec: Any = None) -> Dict[str, Any]:
    """Replay step ``step_id`` of run ``run_id`` against ``handler`` (sync or async).

    Returns a report: ``status`` (``"ok"``, ``"diverged"`` or ``"crashed"``),
    ``divergences`` (each ``{"key", "reason", "recorded"}``, reason
    ``input_changed``, ``kind_changed``, ``effect_changed``, ``not_recorded`` or
    ``not_requested``), ``completed`` (the handler returned, or continued as a new
    run: ``result`` is then ``{"continued_as": id}``), ``stopped_at`` (the
    key where the recording ended), ``requested`` keys, the handler's ``result``
    (or the traceback when it crashed) and the step's recorded ``step_status``.
    ``client`` is a ``Client`` with read access to the run.
    """
    base = f"/v1/runs/{urllib.parse.quote(run_id, safe='')}/steps/{urllib.parse.quote(step_id, safe='')}"
    bundle = client.get(base + "/replay")
    envelope = bundle["envelope"]
    fake = _ReplayClient(client, base + "/replay-check")
    identity = {"workflow_id": envelope["workflow_id"], "attempt_id": envelope["attempt_id"], "claim_id": "replay"}
    ctx = Context(fake, identity, envelope, codec)
    report: Dict[str, Any] = {"status": "ok", "divergences": [], "completed": False, "stopped_at": None,
                              "requested": fake.requested, "result": None, "step_status": bundle["step_status"]}
    try:
        result = handler(ctx)
        if inspect.isawaitable(result):
            result = asyncio.run(result)
    except _Stop as stop:
        answer = stop.answer
        if answer.get("reason") == "frontier":
            report["stopped_at"] = answer.get("key")
        else:
            report.update(status="diverged", divergences=[answer["divergence"]],
                          stopped_at=answer["divergence"].get("key"))
        return report
    except Failed as failed:
        result = {"failed": failed.output}
    except ContinueAsNew as c:
        # The step completes as the run continues, with this output.
        result = {"continued_as": c.workflow_id}
    except Exception:  # noqa: BLE001 - the report carries it
        report.update(status="crashed", result=traceback.format_exc())
        return report
    done = client.post(base + "/replay-check", {"requested": list(fake.requested), "done": True})
    report.update(status=done["status"], divergences=done["divergences"], completed=True, result=result)
    return report
