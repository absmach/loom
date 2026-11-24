"""Discover, claim and run remote attempts for registered Python handlers."""

from __future__ import annotations

import logging
import threading
from typing import Any, Callable, Dict, Iterable, Optional, Tuple

from .client import Client, LoomError, TransportError
from .context import ContinueAsNew, Context, Failed, UnresolvedEffect, Yield

log = logging.getLogger("loom_worker")

Handler = Callable[[Context], Any]


class Result:
    """Return from a handler to attach a receipt to a completed result."""

    def __init__(self, output: Any = None, receipt_ref: Optional[str] = None):
        self.output = output
        self.receipt_ref = receipt_ref


class Worker:
    """Runs handlers for ``{(operation, version): handler}`` against one Loom service.

    Use a worker credential. Each claimed attempt runs ``handler(ctx)`` while a
    background thread renews its lease. Return a JSON value (or ``Result``) to
    complete, raise ``Failed`` for a definite failure; ``ctx.sleep``, ``ctx.wait``
    and ``ctx.join`` end the attempt by yielding. Any other exception is reported as
    ``uncertain`` with reason ``executor_failed``: for a journaled operation whose
    open entries are all safe to repeat, Loom then starts a new attempt at once.
    """

    def __init__(self, client: Client, handlers: Dict[Tuple[str, str], Handler],
                 name: str = "python", heartbeat_s: float = 10.0,
                 labels: Optional[Dict[str, str]] = None, instance: Optional[str] = None):
        """``labels`` (up to 16 string pairs, e.g. ``{"gpu": "a100"}``) are matched against a
        step's ``placement``; ``instance`` names this process for sticky definitions
        (default: ``name``). Both are sent with discovery and claims."""
        if not handlers:
            raise ValueError("register at least one handler")
        self.client = client
        self.handlers = dict(handlers)
        self.name = name
        self.heartbeat_s = heartbeat_s
        self.placement = {"labels": dict(labels or {}), "worker_instance": instance or name}

    def operations(self) -> list:
        return [{"operation": n, "version": v} for (n, v) in sorted(self.handlers)]

    def discover(self) -> Iterable[Dict[str, Any]]:
        after = None
        while True:
            body: Dict[str, Any] = {"operations": self.operations(), "limit": 32, **self.placement}
            if after:
                body["after_id"] = after
            page = self.client.post("/v1/worker/discover", body)
            yield from page.get("attempts", [])
            if page.get("scan_complete", True) or not page.get("after_id"):
                return
            after = page["after_id"]

    def run_once(self) -> int:
        """Handle every currently discoverable attempt; returns how many ran."""
        handled = 0
        for item in list(self.discover()):
            if self.handle(item):
                handled += 1
        return handled

    def run(self, stop: threading.Event, poll_s: float = 0.5) -> None:
        """Poll until ``stop`` is set. Errors are logged and polling continues."""
        while not stop.is_set():
            try:
                if self.run_once() == 0:
                    stop.wait(poll_s)
            except (LoomError, TransportError) as err:
                log.warning("discovery failed: %s", err)
                stop.wait(poll_s)

    def handle(self, item: Dict[str, Any]) -> bool:
        identity = {"workflow_id": item["workflow_id"], "attempt_id": item["attempt_id"],
                    "claim_id": f"{self.name}-{item['attempt_id']}"}
        try:
            claim = self.client.post("/v1/worker/claim", {**identity, **self.placement})
            self.client.post("/v1/worker/start", identity)
        except LoomError as err:
            # Another worker owns it, the lease passed, or authority changed.
            log.info("skipping %s: %s", item["attempt_id"], err.code)
            return False
        envelope = claim["envelope"]
        handler = self.handlers.get((envelope["operation"], envelope["operation_version"]))
        if handler is None:
            return False
        ctx = Context(self.client, identity, envelope)
        stop = threading.Event()
        beat = threading.Thread(target=self._heartbeat, args=(identity, ctx, stop), daemon=True)
        beat.start()
        try:
            completion = self._run(handler, ctx)
        finally:
            stop.set()
            beat.join(timeout=self.heartbeat_s + 1)
        self.client.post("/v1/worker/complete", {**identity, **completion})
        return True

    def _run(self, handler: Handler, ctx: Context) -> Dict[str, Any]:
        return run_handler(handler, ctx)

    def _heartbeat(self, identity: Dict[str, str], ctx: Context, stop: threading.Event) -> None:
        sequence = 0
        while not stop.wait(self.heartbeat_s):
            sequence += 1
            try:
                reply = self.client.post("/v1/worker/heartbeat", {**identity, "sequence": sequence})
                if reply.get("cancel_requested"):
                    ctx.cancelled.set()
            except (LoomError, TransportError) as err:
                log.warning("heartbeat failed for %s: %s", identity["attempt_id"], err)
                ctx.cancelled.set()
                return


def run_handler(handler: Handler, ctx: Context, receipt_prefix: str = "loom-python") -> Dict[str, Any]:
    """Run a handler for one attempt and map its result to a completion body.

    A value or ``Result`` completes, ``Failed`` fails, a pause yields, and any other
    exception is reported as ``uncertain``. Shared by ``Worker`` and the push handler.
    """
    receipt = f"{receipt_prefix}:{ctx.attempt_id}"
    try:
        value = handler(ctx)
    except Yield as y:
        return {"outcome": "yielded", "output": None, "receipt_ref": "loom:yield:" + y.key}
    except ContinueAsNew as c:
        return {"outcome": "completed", "output": {"continued_as": c.workflow_id},
                "receipt_ref": f"loom:continue:{c.workflow_id}"}
    except UnresolvedEffect as u:
        return {"outcome": "uncertain", "output": {"reason": "unresolved_effect", "key": u.key},
                "receipt_ref": receipt}
    except Failed as f:
        body = {"outcome": "failed", "output": f.output, "receipt_ref": receipt}
        if f.retryable is not None:
            body["retryable"] = f.retryable
        if f.retry_after_ms is not None:
            body["retry_after_ms"] = f.retry_after_ms
        return body
    except Exception:  # noqa: BLE001 - reported to Loom, never swallowed silently
        log.exception("handler raised for %s", ctx.attempt_id)
        return {"outcome": "uncertain", "output": {"reason": "executor_failed"}, "receipt_ref": receipt}
    if isinstance(value, Result):
        return {"outcome": "completed", "output": value.output,
                "receipt_ref": value.receipt_ref or receipt}
    return {"outcome": "completed", "output": value, "receipt_ref": receipt}
