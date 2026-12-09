# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Discover, claim and run remote attempts for registered Python handlers."""

from __future__ import annotations

import logging
import threading
import time
from typing import Any, Callable, Dict, Iterable, Optional, Tuple

from .client import Client, LoomError, TransportError
from .context import LOST, ContinueAsNew, Context, EffectUncertain, Failed, UnresolvedEffect, Yield, unreachable

log = logging.getLogger("loom_worker")

Handler = Callable[[Context], Any]


class Result:
    """Return from a handler to attach a receipt to a completed result."""

    def __init__(self, output: Any = None, receipt_ref: Optional[str] = None):
        self.output = output
        self.receipt_ref = receipt_ref


def renew_every(heartbeat_s: float, lease_ms: Any) -> float:
    """Renew at the configured interval, but at least three times per granted lease."""
    if isinstance(lease_ms, (int, float)) and lease_ms > 0:
        return max(0.25, min(heartbeat_s, lease_ms / 3000.0))
    return heartbeat_s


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
                 labels: Optional[Dict[str, str]] = None, instance: Optional[str] = None,
                 hooks: Optional["Hooks"] = None, codec: Any = None,
                 build_id: Optional[str] = None):
        """``labels`` (up to 16 string pairs, e.g. ``{"gpu": "a100"}``) are matched against a
        step's ``placement``; ``instance`` names this process for sticky definitions
        (default: ``name``). ``build_id`` names this deployment's build: runs pinned
        to a build are claimed only by workers reporting it (worker versioning). All
        three are sent with discovery and claims. ``hooks`` are
        lifecycle hooks for every attempt (``Hooks``). ``codec`` (``AesGcmCodec``)
        encrypts step values, outputs, child inputs and stream data sent to Loom and
        decrypts what the handler reads."""
        if not handlers:
            raise ValueError("register at least one handler")
        self.client = client
        self.handlers = dict(handlers)
        self.name = name
        self.heartbeat_s = heartbeat_s
        self.hooks = hooks
        self.codec = codec
        self._active: Dict[str, Any] = {}
        self._active_lock = threading.Lock()
        self._query_thread: Optional[threading.Thread] = None
        self.placement = {"labels": dict(labels or {}), "worker_instance": instance or name}
        if build_id:
            self.placement["build_id"] = build_id

    def operations(self) -> list:
        return [{"operation": n, "version": v} for (n, v) in sorted(self.handlers)]

    def discover(self, wait_ms: int = 0) -> Iterable[Dict[str, Any]]:
        """Every currently discoverable attempt. With ``wait_ms``, an empty first page
        waits up to that long for an attempt to be queued; Loom answers the moment one
        is, so there is no polling delay."""
        after = None
        while True:
            body: Dict[str, Any] = {"operations": self.operations(), "limit": 32, **self.placement}
            timeout = None
            if after:
                body["after_id"] = after
            elif wait_ms > 0:
                body["wait_ms"] = wait_ms
                timeout = self.client.timeout + wait_ms / 1000
            page = (self.client.post("/v1/worker/discover", body, timeout) if timeout
                    else self.client.post("/v1/worker/discover", body))
            yield from page.get("attempts", [])
            if page.get("scan_complete", True) or not page.get("after_id"):
                return
            after = page["after_id"]

    def run_once(self, wait_ms: int = 0) -> int:
        """Handle every currently discoverable attempt; returns how many ran."""
        handled = 0
        for item in list(self.discover(wait_ms)):
            if self.handle(item):
                handled += 1
        return handled

    def run(self, stop: threading.Event, poll_s: float = 0.5, wait_ms: int = 5000) -> None:
        """Work until ``stop`` is set. Idle discovery waits up to ``wait_ms`` for new
        attempts, handed over as soon as they are queued (so ``stop`` takes effect
        within that time); a server without waiting discovery is polled every
        ``poll_s``. Errors are logged and work continues."""
        wait = wait_ms
        while not stop.is_set():
            try:
                if self.run_once(wait) == 0 and not wait:
                    stop.wait(poll_s)
            except LoomError as err:
                if wait and err.status == 422:
                    wait = 0  # An older server: poll instead.
                    continue
                log.warning("discovery failed: %s", err)
                stop.wait(poll_s)
            except TransportError as err:
                log.warning("discovery failed: %s", err)
                stop.wait(poll_s)

    def handle(self, item: Dict[str, Any]) -> bool:
        identity = {"workflow_id": item["workflow_id"], "attempt_id": item["attempt_id"],
                    "claim_id": f"{self.name}-{item['attempt_id']}"}
        try:
            asked = time.monotonic()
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
        ctx = Context(self.client, identity, envelope, self.codec)
        ctx.lease_until = asked + (claim.get("lease_ms") or 30_000) / 1000
        with self._active_lock:
            self._active[identity["attempt_id"]] = (identity, ctx)
        # Poll for queries only once the step registers a handler (ctx.on_query).
        ctx.on_query_handler = self._start_queries
        stop = threading.Event()
        every = renew_every(self.heartbeat_s, claim.get("lease_ms"))
        beat = threading.Thread(target=self._heartbeat, args=(identity, ctx, stop, every), daemon=True)
        beat.start()
        try:
            completion = self._run(handler, ctx)
        finally:
            stop.set()
            with self._active_lock:
                self._active.pop(identity["attempt_id"], None)
        if ctx.lost:
            # Another attempt carries the step on; this one's report would be stale.
            log.info("abandoning %s: Loom says it is no longer this worker's", identity["attempt_id"])
            return True
        ctx._post("/v1/worker/complete", {**identity, **completion})
        return True

    def _run(self, handler: Handler, ctx: Context) -> Dict[str, Any]:
        return run_handler(handler, ctx, hooks=self.hooks)

    def _start_queries(self) -> None:
        with self._active_lock:
            if self._query_thread is None or not self._query_thread.is_alive():
                self._query_thread = threading.Thread(target=self._poll_queries, daemon=True)
                self._query_thread.start()

    def _poll_queries(self) -> None:
        """While attempts run, long-poll Loom for queries to them and answer each with
        the handler the step registered (``ctx.on_query``)."""
        while True:
            with self._active_lock:
                attempts = [identity for identity, ctx in self._active.values() if ctx.query_handlers]
                if not attempts:
                    self._query_thread = None
                    return
            try:
                reply = self.client.post("/v1/worker/queries", {"attempts": attempts, "wait_ms": 5000})
            except LoomError as err:
                if err.status == 404:  # a server without queries
                    with self._active_lock:
                        self._query_thread = None
                    return
                threading.Event().wait(1.0)
                continue
            except TransportError:
                threading.Event().wait(1.0)
                continue
            for query in reply.get("queries") or []:
                self._answer(query)

    def _answer(self, query: Dict[str, Any]) -> None:
        with self._active_lock:
            active = self._active.get(query["attempt_id"])
        if active is None:
            return
        identity, ctx = active
        body: Dict[str, Any] = {**identity, "query_id": query["query_id"]}
        handler = ctx.query_handlers.get(query["name"])
        try:
            if handler is None:
                body["error"] = "unknown_query"
            else:
                body["result"] = ctx.codec.encode(handler(ctx.codec.decode(query.get("args"))))
        except Exception as err:  # noqa: BLE001 - reported as query_failed
            log.warning("query %s failed for %s: %s", query["name"], identity["attempt_id"], err)
            body["error"] = "query_failed"
        try:
            self.client.post("/v1/worker/query_answer", body)
        except (LoomError, TransportError) as err:
            log.warning("query answer failed for %s: %s", identity["attempt_id"], err)

    def _heartbeat(self, identity: Dict[str, str], ctx: Context, stop: threading.Event, every: float) -> None:
        sequence, wait = 1, every
        while not stop.wait(wait):
            asked = time.monotonic()
            try:
                reply = self.client.post("/v1/worker/heartbeat", {**identity, "sequence": sequence})
                sequence, wait = sequence + 1, every
                if reply.get("cancel_requested"):
                    ctx.cancelled.set()
                else:
                    ctx.lease_until = asked + (reply.get("lease_ms") or 30_000) / 1000
            except (LoomError, TransportError) as err:
                if stop.is_set():
                    return  # The attempt is being reported, or was.
                if unreachable(err) and time.monotonic() < ctx.lease_until:
                    wait = 0.2  # The same renewal again, while the lease holds.
                    continue
                log.warning("heartbeat failed for %s: %s", identity["attempt_id"], err)
                if isinstance(err, LoomError) and err.code in LOST:
                    ctx.lost = True
                ctx.cancelled.set()
                return


class Hooks:
    """Lifecycle hooks run for every attempt, by ``Worker`` and ``PushHandler``.

    Hooks run on every attempt, so a step that pauses and resumes starts again with
    ``on_start`` (``ctx.generation`` tells attempts apart). ``middleware`` functions
    ``fn(ctx, next)`` wrap ``on_start`` and the handler, outermost first, and return
    ``next()``. ``on_start`` and middleware fail the attempt like the handler when they
    raise. ``on_success(ctx, output)``, ``on_failure(ctx, completion)`` (failed or
    uncertain), ``on_wait(ctx, completion)`` (yielded) and then
    ``on_complete(ctx, completion)`` see the outcome being reported; their errors are
    logged only. They describe this attempt: the run's own ``on_failure`` handler
    covers a run that finally fails.
    """

    def __init__(self, on_start=None, on_success=None, on_failure=None, on_wait=None, on_complete=None,
                 middleware=()):
        self.on_start = on_start
        self.on_success = on_success
        self.on_failure = on_failure
        self.on_wait = on_wait
        self.on_complete = on_complete
        self.middleware = list(middleware)


def run_handler(handler: Handler, ctx: Context, receipt_prefix: str = "loom-python",
                hooks: Optional[Hooks] = None) -> Dict[str, Any]:
    """Run a handler for one attempt and map its result to a completion body.

    A value or ``Result`` completes, ``Failed`` fails, a pause yields, and any other
    exception is reported as ``uncertain``. Shared by ``Worker`` and the push handler.
    """
    hooks = hooks or Hooks()

    def inner():
        if hooks.on_start is not None:
            hooks.on_start(ctx)
        return handler(ctx)

    run = inner
    for middleware in reversed(hooks.middleware):
        run = (lambda m, nxt: lambda: m(ctx, nxt))(middleware, run)
    completion, user = _settle(run, ctx, receipt_prefix)
    outcome = completion["outcome"]
    try:
        if outcome == "completed" and hooks.on_success is not None:
            hooks.on_success(ctx, completion["output"])
        if outcome == "yielded" and hooks.on_wait is not None:
            hooks.on_wait(ctx, completion)
        if outcome in ("failed", "uncertain") and hooks.on_failure is not None:
            hooks.on_failure(ctx, completion)
        if hooks.on_complete is not None:
            hooks.on_complete(ctx, completion)
    except Exception:  # noqa: BLE001 - the outcome is already settled
        log.exception("lifecycle hook failed for %s", ctx.attempt_id)
    # Encrypt what the handler returned; Loom's own reasons stay readable to it.
    if user:
        completion["output"] = ctx.codec.encode(completion["output"])
    return completion


def _settle(run: Callable[[], Any], ctx: Context, receipt_prefix: str) -> Tuple[Dict[str, Any], bool]:
    """The completion body, and whether its output came from the handler."""
    receipt = f"{receipt_prefix}:{ctx.attempt_id}"
    try:
        value = run()
    except Yield as y:
        return {"outcome": "yielded", "output": None, "receipt_ref": "loom:yield:" + y.key}, False
    except ContinueAsNew as c:
        return {"outcome": "completed", "output": {"continued_as": c.workflow_id},
                "receipt_ref": f"loom:continue:{c.workflow_id}"}, False
    except EffectUncertain as e:
        # The code did not handle a call that may have taken effect: a definite,
        # non-retryable failure; another attempt would meet the same uncertainty.
        output = {**(e.result if isinstance(e.result, dict) else {}), "key": e.key}
        return {"outcome": "failed", "output": output, "receipt_ref": receipt, "retryable": False}, False
    except UnresolvedEffect as u:
        return {"outcome": "uncertain", "output": {"reason": "unresolved_effect", "key": u.key},
                "receipt_ref": receipt}, False
    except Failed as f:
        body = {"outcome": "failed", "output": f.output, "receipt_ref": receipt}
        if f.retryable is not None:
            body["retryable"] = f.retryable
        if f.retry_after_ms is not None:
            body["retry_after_ms"] = f.retry_after_ms
        return body, True
    except Exception:  # noqa: BLE001 - reported to Loom, never swallowed silently
        if getattr(ctx, "lost", False):
            log.info("attempt %s ended: Loom says it is no longer this worker's", ctx.attempt_id)
        else:
            log.exception("handler raised for %s", ctx.attempt_id)
        return {"outcome": "uncertain", "output": {"reason": "executor_failed"}, "receipt_ref": receipt}, False
    if isinstance(value, Result):
        return {"outcome": "completed", "output": value.output,
                "receipt_ref": value.receipt_ref or receipt}, True
    return {"outcome": "completed", "output": value, "receipt_ref": receipt}, True
