# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""The journal API a handler uses inside one claimed attempt."""

from __future__ import annotations

import asyncio
import email.utils
import inspect
import math
import threading
import time
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple, Union

from .client import Client, LoomError, TransportError
from .codec import PlainCodec

EFFECTS = ("read_only", "billable", "idempotent_mutation", "uncertain_mutation")


# Codes that mean an attempt is no longer this worker's to finish.
LOST = ("lease_expired", "attempt_not_running")


def unreachable(err: Exception) -> bool:
    """Loom did not answer, or something before it did: it may be restarting."""
    return isinstance(err, TransportError) or (isinstance(err, LoomError) and err.status in (502, 503, 504))



class Yield(BaseException):
    """Raised by ``sleep``, ``wait`` and ``join`` the first time they are called.

    It ends the attempt; the worker reports it as ``yielded`` and Loom resumes the
    step with a new attempt later. Handlers must not catch it. It derives from
    BaseException so a broad ``except Exception`` does not swallow it.
    """

    def __init__(self, key: str):
        super().__init__(key)
        self.key = key


class UnresolvedEffect(BaseException):
    """An uncertain effect a lost attempt left open that ``reconcile`` could not settle.

    The attempt ends ``uncertain`` with reason ``unresolved_effect`` and the
    operation's recovery policy decides: suspend for a person or fail the step. Like
    ``Yield`` it derives from BaseException, so ``except Exception`` does not catch it.
    """

    def __init__(self, key: str):
        super().__init__(key)
        self.key = key


class ContinueAsNew(BaseException):
    """Raised by ``continue_as_new`` to end the handler; the step completes with
    ``{"continued_as": workflow_id}``. Like ``Yield`` it is a BaseException."""

    def __init__(self, workflow_id: str):
        super().__init__(workflow_id)
        self.workflow_id = workflow_id


class Failed(Exception):
    """Raise from a handler to report a definite failure.

    ``retryable=False`` makes the failure final even under a step retry policy;
    ``retry_after_ms`` asks Loom to wait at least that long before a retry. Raised
    inside a ``step`` with a ``retry`` policy, it sets that call's wait instead.
    """

    def __init__(self, output: Any = None, retryable: Optional[bool] = None,
                 retry_after_ms: Optional[int] = None):
        super().__init__(output)
        self.output = output
        self.retryable = retryable
        self.retry_after_ms = retry_after_ms


class StepError(Exception):
    """A journaled step recorded a failure (``result`` is what the step returned)."""

    def __init__(self, key: str, result: Any):
        super().__init__(f"step {key} failed: {result!r}")
        self.key = key
        self.result = result


class EffectUncertain(StepError):
    """A call that may or may not have taken effect: a lost attempt left it open and
    its reconcile check could not tell. Loom never repeats it on its own; it records
    the call as ``uncertain`` and raises this now and on every later attempt, so the
    code (or, through the agent adapters, the model) decides: look the effect up, ask
    the user, or repeat it under a new key. ``result`` is ``{"reason":
    "outcome_unknown", "idempotency_key": ...}``. Uncaught, it fails the step (not
    retryable). Raised when the operation's ``on_unresolved`` is ``surface``, the
    default."""

    def __init__(self, key: str, result: Any):
        super().__init__(key, result)
        self.idempotency_key = (result or {}).get("idempotency_key") if isinstance(result, dict) else None

    def __str__(self) -> str:
        return f"step {self.key} may or may not have taken effect"


class Context:
    """One claimed attempt. Created by the worker; passed to the handler."""

    def __init__(self, client: Client, identity: Dict[str, str], envelope: Dict[str, Any], codec: Any = None):
        self._client = client
        self.identity = identity
        # Payload encryption (AesGcmCodec): values go to Loom encrypted and come back
        # decrypted; the attempt's input is decrypted here.
        self.codec = codec or PlainCodec()
        self.envelope = {**envelope, "input": self.codec.decode(envelope.get("input", {}))}
        self.cancelled = threading.Event()
        # Until when (time.monotonic) this attempt is surely still this worker's. The
        # worker sets it; requests keep trying to reach a restarting Loom until then.
        self.lease_until = 0.0
        # Loom said this attempt is no longer this worker's (its lease expired, or it
        # was replaced): the worker abandons it without reporting, as if it had died.
        self.lost = False
        # Push invocations only: when Loom stops waiting, and a hook the push handler
        # uses to pause before a new step when time runs short.
        self.deadline_unix_ms: Optional[int] = None
        self.before_step: Optional[Callable[[str], None]] = None
        self.query_handlers: Dict[str, Callable[[Any], Any]] = {}
        # Set by Worker: starts its query poll when a handler is registered.
        self.on_query_handler: Optional[Callable[[], None]] = None

    def on_query(self, name: str, fn: Callable[[Any], Any]) -> None:
        """Answer queries named ``name`` while this attempt runs: ``fn(args)`` returns
        JSON read from the step's live state, such as its progress. Callers ask with
        ``client.query(run_id, name, args)``; nothing is recorded. The handler runs on
        the worker's query thread, so read shared state safely. Only remote workers
        answer queries (not push functions)."""
        self.query_handlers[name] = fn
        if self.on_query_handler is not None:
            self.on_query_handler()

    @property
    def remaining_ms(self) -> float:
        """Milliseconds left before this push invocation's deadline, or infinity."""
        if self.deadline_unix_ms is None:
            return float("inf")
        return self.deadline_unix_ms - time.time() * 1000

    @property
    def input(self) -> Dict[str, Any]:
        """The step input: ``{"workflow": ..., "step": ..., "dependencies": ...}``."""
        return self.envelope.get("input", {})

    @property
    def workflow_input(self) -> Any:
        return self.input.get("workflow")

    @property
    def attempt_id(self) -> str:
        return self.identity["attempt_id"]

    @property
    def schedule(self) -> Optional[Dict[str, Any]]:
        """The schedule slot this run serves, or None: ``schedule_id``, ``occurrence_id``,
        ``kind`` (``scheduled``, ``manual`` or ``backfill``) and ``scheduled_for_unix_ms``."""
        return self.envelope.get("schedule")

    @property
    def generation(self) -> int:
        return self.envelope.get("generation", 1)

    def _post(self, path: str, body: Dict[str, Any]) -> Any:
        while True:
            try:
                return self._client.post(path, body)
            except (LoomError, TransportError) as err:
                if unreachable(err) and time.monotonic() < self.lease_until:
                    time.sleep(0.2)
                    continue
                if isinstance(err, LoomError) and err.code in LOST:
                    self.lost = True
                    self.cancelled.set()
                raise

    def _begin(self, fields: Dict[str, Any]) -> Dict[str, Any]:
        if "input" in fields:
            fields = {**fields, "input": self.codec.encode(fields["input"])}
        reply = self._post("/v1/worker/journal_begin", {**self.identity, **fields})
        if isinstance(reply, dict) and "result" in reply:
            reply = {**reply, "result": self.codec.decode(reply["result"])}
        return reply

    def step(self, key: str, effect: str, fn: Callable[..., Any], input: Any = None,
             reconcile: Optional[Callable[[Optional[str]], Optional[Dict[str, Any]]]] = None,
             cache: Optional[Dict[str, Any]] = None, circuit_breaker: Optional[str] = None,
             wait_ms: int = 10_000, compensate: Optional[Dict[str, Any]] = None,
             output_schema: Optional[Dict[str, Any]] = None,
             retry: Optional[Dict[str, Any]] = None) -> Any:
        """Run ``fn`` once for this step, or return its recorded result.

        ``fn`` returns the JSON result; a one-argument ``fn`` receives the entry's
        idempotency key, the same on every attempt. Raise ``StepFailure(result)`` inside
        it to record a failure; this then raises ``StepError`` now and on later attempts.
        Any other exception leaves the entry open and propagates; Loom decides recovery
        from ``effect`` and the operation's recovery policy (read_only,
        idempotent_mutation and, by default, billable entries run again on a new
        attempt; an open uncertain_mutation entry goes to the next attempt, whose
        ``reconcile`` settles it). ``reconcile(idempotency_key)`` returns ``{"completed":
        result}``, ``{"failed": result}``, ``{"not_started": True}`` (the call runs now) or
        None when it cannot tell; then ``EffectUncertain`` is raised (by default) instead
        of repeating the call.

        ``cache={"ttl_ms": ms}`` (1 s to 30 days, optional ``"name"``) returns a result any
        run in the same scope recorded for the same input within ``ms`` without running
        ``fn``, and stores this one for later runs: for ``read_only`` and ``billable``
        calls, such as model calls with identical prompts.

        ``circuit_breaker=name`` guards the call with the instance's circuit breaker:
        while it is open ``fn`` does not run. This waits in the worker up to
        ``wait_ms`` (default 10,000, at most 60,000) for it to let the call through; a
        longer wait pauses the step without holding this worker (like ``sleep``), and
        it resumes and asks again. An exception raised by ``fn`` counts as a failure
        of the dependency; a ``StepFailure`` is the code's own decision and does not.

        ``compensate={"operation": name, "version": v, "input": value}`` registers this
        call's undo (a saga step): if the run ends failed, cancelled or rejected after
        the call completed (or with its outcome uncertain), a compensation run calls
        that operation, newest undo first, with step input ``{workflow_id, step_id,
        call, status, input, output, run_input}``.

        ``output_schema`` (the input_schema subset of JSON Schema) checks the completed
        result when it is recorded: one that does not satisfy it is recorded as the
        call's failure and ``StepError`` is raised with ``{"reason":
        "output_schema_mismatch", "path", "error", "output"}``; a later attempt runs the
        call again.

        ``retry={"max_attempts": n, "initial_delay_ms": 1000, "backoff_factor":
        2, "max_delay_ms": 60000}`` gives this call its own retries: when ``fn``
        raises, Loom lets it run again up to ``n`` tries in all, waiting
        ``initial_delay_ms`` and then ``backoff_factor`` times longer each time
        (at most ``max_delay_ms``). Waits up to ``wait_ms`` happen here; longer ones
        pause the step without holding this worker. The step's other calls are not
        repeated and its attempts are not used up. When no tries are left the call is
        recorded failed and ``StepError`` is raised with ``{"reason":
        "retries_exhausted", "tries", "error": {"type", "message"}}``, which the code
        may catch. A ``StepFailure`` is not retried. Not for ``uncertain_mutation``.

        A provider's "try again in N seconds" is respected: the wait is never shorter
        than the error's ``retry_after_ms`` (``raise Failed(..., retry_after_ms=n)``), or
        the ``Retry-After`` header of the HTTP response the error carries
        (``error.response.headers`` or ``error.headers``, as in httpx, requests and the
        model providers' libraries).
        """
        while True:
            state, value = self._open(key, effect, input, reconcile, cache, circuit_breaker, wait_ms,
                                      compensate, output_schema, retry)
            if state == "done":
                return value
            try:
                # A one-argument fn receives the entry's idempotency key, stable across
                # attempts, for APIs that deduplicate.
                result = fn(value) if _takes_argument(fn) else fn()
            except StepFailure as failure:
                raise StepError(key, self._commit(key, "failed", failure.result)) from None
            except Exception as error:
                if retry is None:
                    raise
                self._retry(key, error)
                continue
            return self._commit(key, "completed", result)

    async def step_async(self, key: str, effect: str, fn: Callable[..., Any], input: Any = None,
                         reconcile: Optional[Callable[[Optional[str]], Optional[Dict[str, Any]]]] = None,
                         cache: Optional[Dict[str, Any]] = None, circuit_breaker: Optional[str] = None,
                         wait_ms: int = 10_000, compensate: Optional[Dict[str, Any]] = None,
                         output_schema: Optional[Dict[str, Any]] = None,
                         retry: Optional[Dict[str, Any]] = None) -> Any:
        """``step`` for async code: ``fn`` is an async function (no argument, or the
        idempotency key). The journal requests run in a thread, so the event loop
        keeps running; use it from agent frameworks built on asyncio."""
        while True:
            state, value = await asyncio.to_thread(self._open, key, effect, input, reconcile, cache,
                                                   circuit_breaker, wait_ms, compensate, output_schema, retry)
            if state == "done":
                return value
            try:
                result = await (fn(value) if _takes_argument(fn) else fn())
            except StepFailure as failure:
                raise StepError(key, await asyncio.to_thread(self._commit, key, "failed", failure.result)) from None
            except Exception as error:
                if retry is None:
                    raise
                await asyncio.to_thread(self._retry, key, error)
                continue
            return await asyncio.to_thread(self._commit, key, "completed", result)

    def _open(self, key: str, effect: str, input: Any,
              reconcile: Optional[Callable[[Optional[str]], Optional[Dict[str, Any]]]],
              cache: Optional[Dict[str, Any]] = None, circuit_breaker: Optional[str] = None,
              wait_ms: int = 10_000, compensate: Optional[Dict[str, Any]] = None,
              output_schema: Optional[Dict[str, Any]] = None,
              retry: Optional[Dict[str, Any]] = None) -> Tuple[str, Any]:
        """Begin an entry: ``("done", result)`` when it is recorded or a reconcile check
        settled it, else ``("run", idempotency_key)``."""
        if effect not in EFFECTS:
            raise ValueError(f"unknown effect {effect!r}")
        if self.before_step is not None:
            self.before_step(key)
        fields: Dict[str, Any] = {"key": key, "effect": effect, "input": input}
        if cache:
            fields["cache"] = dict(cache)
        if output_schema:
            fields["output_schema"] = output_schema
        if compensate:
            fields["compensate"] = {
                "operation": compensate["operation"],
                "operation_version": compensate.get("version", compensate.get("operation_version")),
                "input": compensate.get("input"),
            }
        if retry is not None:
            fields["retry"] = dict(retry)
            fields["wait_ms"] = wait_ms
        reply = self._guarded(fields, circuit_breaker, wait_ms) if circuit_breaker else self._begin(fields)
        # A call between tries whose backoff has not passed yet.
        while reply["state"] == "retry":
            self._wait(reply["retry_after_ms"])
            reply = self._begin(fields)
        state = reply["state"]
        if state == "yield":
            # The run is paused: the call does not run and the attempt ends.
            raise Yield(key)
        if state == "completed":
            return "done", reply.get("result")
        if state == "failed":
            raise StepError(key, reply.get("result"))
        if state == "uncertain":
            raise EffectUncertain(key, reply.get("result"))
        if state == "unknown":
            answer = reconcile(reply.get("idempotency_key")) if reconcile else None
            if answer and "completed" in answer:
                return "done", self._commit(key, "completed", answer["completed"])
            if answer and "failed" in answer:
                raise StepError(key, self._commit(key, "failed", answer["failed"]))
            if not (answer and answer.get("not_started")):
                if reply.get("on_unresolved") != "surface":
                    raise UnresolvedEffect(key)
                unknown = {"reason": "outcome_unknown", "idempotency_key": reply.get("idempotency_key")}
                raise EffectUncertain(key, self._commit(key, "uncertain", unknown))
        return "run", reply.get("idempotency_key")

    def _retry(self, key: str, error: Exception) -> None:
        """Report that the call raised; wait out its backoff, or end the attempt
        (``Yield``) for a long one, or raise ``StepError`` when no tries are left."""
        described = {"type": type(error).__name__, "message": str(error)[:2000]}
        body = {**self.identity, "key": key, "outcome": "retry", "result": self.codec.encode(described)}
        asked = _retry_after_ms(error)
        if asked is not None:
            body["retry_after_ms"] = asked
        reply = self._post("/v1/worker/journal_commit", body)
        if reply["state"] == "retry":
            self._wait(reply["retry_after_ms"])
        elif reply["state"] == "yield":
            raise Yield(key)
        else:
            raise StepError(key, self.codec.decode(reply.get("result"))) from error

    def _wait(self, ms: int) -> None:
        if self.cancelled.wait(ms / 1000):
            raise LoomError(0, "cancelled")

    def _commit(self, key: str, outcome: str, result: Any) -> Any:
        """Record the call's outcome; returns the result as Loom recorded it, which is
        what a later attempt reads back, so the first run and a replay see the same
        value (dict keys in Loom's order, tuples as lists). A server before 0.5 does
        not send it back; then the value given is returned."""
        reply = self._post("/v1/worker/journal_commit",
                                  {**self.identity, "key": key, "outcome": outcome, "result": self.codec.encode(result)})
        recorded = self.codec.decode(reply["result"]) if isinstance(reply, dict) and "result" in reply else result
        # A completed result the call's output_schema refused is recorded as its failure.
        if outcome == "completed" and isinstance(reply, dict) and reply.get("state") == "failed":
            raise StepError(key, recorded)
        return recorded

    def emit(self, channel: str, data: Any) -> int:
        """Append ``data`` (JSON) to the run's output stream; returns its sequence.

        Readers follow the stream with ``Client.follow`` or the JavaScript client.
        Batch tokens (for example every 100 ms) rather than emitting each one.
        """
        reply = self._post("/v1/worker/stream_emit", {**self.identity, "channel": channel,
                                                              "data": self.codec.encode(data)})
        return reply["sequence"]

    def sleep_until(self, key: str, until: Any) -> None:
        """Pause the step until ``until`` (a datetime or Unix milliseconds) without holding
        this worker. The duration is fixed when the sleep is first recorded."""
        at = until.timestamp() * 1000 if hasattr(until, "timestamp") else float(until)
        self._pause({"key": key, "kind": "sleep", "until_unix_ms": int(at)})

    def update_metadata(self, updates: List[Dict[str, Any]]) -> Dict[str, Any]:
        """Update the run's metadata: a small JSON object (progress, phase, counters)
        that clients read with the run while it works. The last write wins and nothing
        is journaled. ``updates`` is ``[{"op": "set", "key": k, "value": v} |
        {"op": "delete", "key": k}]``, applied in order, atomically."""
        reply = self._post("/v1/worker/metadata", {**self.identity, "updates": updates})
        return reply["metadata"]

    def set_metadata(self, key: str, value: Any) -> Dict[str, Any]:
        """Set one metadata key; see ``update_metadata``."""
        return self.update_metadata([{"op": "set", "key": key, "value": value}])

    def log(self, level: str, message: str, **fields: Any) -> int:
        """Record a structured log line in the run's output stream (channel ``log``)."""
        return self.emit("log", {"level": level, "message": str(message), "fields": fields,
                                 "at_unix_ms": int(time.time() * 1000)})

    def rate_limit(self, key: str, limiter: str, units: int = 1, limit_key: Optional[str] = None,
                   wait_ms: int = 10_000) -> Dict[str, Any]:
        """Take ``units`` from the instance's shared rate limiter ``limiter`` before a call.

        ``limit_key`` selects the limiter's bucket (a user, an API key); omitted, the
        shared one. If the units are not there, this waits in the worker up to
        ``wait_ms`` (at most 60,000) for them; a longer wait pauses the step without
        holding this worker (like ``sleep``), and it resumes and asks again once they
        will have refilled. Returns ``{"units", "remaining"}``. Later attempts get the
        recorded grant back without taking units again, so journal the guarded call
        after it.
        """
        until = time.monotonic() + wait_ms / 1000
        while True:
            wait = max(0, min(60_000, int((until - time.monotonic()) * 1000)))
            fields: Dict[str, Any] = {"key": key, "kind": "rate_limit", "limiter": limiter,
                                      "units": units, "wait_ms": wait}
            if limit_key is not None:
                fields["limit_key"] = str(limit_key)
            reply = self._pause(fields)
            if reply["state"] != "retry":
                return reply.get("result")
            if self.cancelled.wait(reply["retry_after_ms"] / 1000):
                raise LoomError(0, "cancelled")

    def settle_rate_limit(self, acquired_key: str, used_units: int,
                          key: Optional[str] = None) -> Dict[str, Any]:
        """Correct the ``rate_limit`` recorded under ``acquired_key`` by the units used.

        The difference is refunded to its bucket or charged, once (for example a model
        response's total tokens after an estimate). Recorded under ``key`` (default
        ``"<acquired_key>:settle"``), so a later attempt does not settle again.
        Returns ``{"delta"}``.
        """
        reply = self._begin({"key": key or f"{acquired_key}:settle", "kind": "rate_limit_settle",
                             "acquired_key": acquired_key, "units": used_units})
        return reply.get("result")

    def score(self, key: str, name: str, value: float, comment: Optional[str] = None) -> Dict[str, Any]:
        """Score this run's result, recorded under ``key`` so later attempts do not
        score it again: ``name`` (such as ``"quality"``), a number ``value`` and an
        optional ``comment``. Returns ``{"recorded": True}``."""
        fields: Dict[str, Any] = {"key": key, "kind": "score", "name": name, "value": value}
        if comment is not None:
            fields["comment"] = comment
        return self._begin(fields).get("result")

    def get_memory(self, key: str, store: str, memory_key: str) -> Dict[str, Any]:
        """Read ``memory_key`` of the durable memory ``store`` in the run's scope.

        Keyed JSON state that outlives runs. Recorded under ``key``, so later attempts
        get the same answer. Returns ``{"value", "revision"}`` (revision 0: absent).
        """
        return self._begin({"key": key, "kind": "memory_get", "store": store,
                            "memory_key": memory_key}).get("result")

    def put_memory(self, key: str, store: str, memory_key: str, value: Any,
                   expected_revision: Optional[int] = None, ttl_ms: Optional[int] = None) -> Dict[str, Any]:
        """Write ``value`` to ``memory_key`` of the durable memory ``store``, once.

        A later attempt gets the recorded result instead of writing again. With
        ``expected_revision`` (0: the key must not exist) a mismatch is not an error but
        ``{"written": False, "revision": current}``; otherwise ``{"written": True, "revision"}``.
        """
        fields: Dict[str, Any] = {"key": key, "kind": "memory_put", "store": store,
                                  "memory_key": memory_key, "value": self.codec.encode(value)}
        if expected_revision is not None:
            fields["expected_revision"] = expected_revision
        if ttl_ms is not None:
            fields["ttl_ms"] = ttl_ms
        return self._begin(fields).get("result")

    def list_memory(self, key: str, store: str, prefix: str = "", after: str = "",
                    limit: int = 20) -> Dict[str, Any]:
        """List keys of the durable memory ``store``, recorded under ``key``: those
        starting with ``prefix``, after the ``after`` cursor, at most ``limit`` (up to
        100), with values within 64 KiB. Returns ``{"entries": [{"key", "value",
        "revision", "updated_at_unix_ms", "expires_at_unix_ms"}], "next"}``. A value too
        large for a page is ``None`` with ``"value_omitted": True``; read it with
        ``get_memory``."""
        return self._begin({"key": key, "kind": "memory_list", "store": store, "prefix": prefix,
                            "after": after, "limit": limit}).get("result")

    def delete_memory(self, key: str, store: str, memory_key: str,
                      expected_revision: Optional[int] = None) -> Dict[str, Any]:
        """Delete ``memory_key`` of the durable memory ``store``, once: ``{"deleted", "revision"}``."""
        fields: Dict[str, Any] = {"key": key, "kind": "memory_delete", "store": store,
                                  "memory_key": memory_key}
        if expected_revision is not None:
            fields["expected_revision"] = expected_revision
        return self._begin(fields).get("result")

    def update_memory(self, key: str, store: str, memory_key: str, fn: Callable[[Any], Any],
                      max_tries: int = 10) -> Dict[str, Any]:
        """Read-modify-write ``memory_key`` of the durable memory ``store``.

        ``fn`` gets the current value (None when absent) and returns the new one, written
        only if nothing else wrote the key in between; otherwise it reads again and calls
        ``fn`` again, up to ``max_tries``. Entries are recorded under ``"<key>:get:<n>"``
        and ``"<key>:put:<n>"``, so ``fn`` must be deterministic. Returns ``{"value", "revision"}``.
        """
        for n in range(max_tries):
            current = self.get_memory(f"{key}:get:{n}", store, memory_key)
            new = fn(current["value"])
            put = self.put_memory(f"{key}:put:{n}", store, memory_key, new,
                                  expected_revision=current["revision"])
            if put["written"]:
                return {"value": new, "revision": put["revision"]}
        raise LoomError(409, f"memory_update_conflict: {store}/{memory_key} kept changing")

    def sleep(self, key: str, duration_ms: int) -> None:
        """Pause the step for ``duration_ms`` without holding this worker."""
        self._pause({"key": key, "kind": "sleep", "duration_ms": duration_ms})

    def receive(self, key: str, timeout_ms: int) -> Optional[Dict[str, Any]]:
        """Receive the next message sent to this run, in send order.

        Returns ``{"message_id", "sequence", "value", "sent_at_unix_ms"}``. If none is
        queued the step waits up to ``timeout_ms`` without holding this worker and
        returns ``None`` on timeout; ``timeout_ms=0`` returns ``None`` at once. Use a
        new key for each receive, e.g. ``f"msg-{turn}"``.
        """
        reply = self._pause({"key": key, "kind": "receive", "timeout_ms": timeout_ms})
        return reply.get("result")

    def wait(self, key: str, signal_name: str, timeout_ms: int,
             schema: Optional[Dict[str, Any]] = None) -> Tuple[bool, Any]:
        """Wait for a named signal. Returns ``(True, value)`` or ``(False, None)`` on timeout.

        With ``schema`` (the input_schema subset of JSON Schema), Loom refuses a
        signal whose value does not satisfy it (``signal_schema_mismatch``) and the
        step keeps waiting, so the code only ever sees a well-formed value."""
        fields = {"key": key, "kind": "wait", "signal_name": signal_name, "timeout_ms": timeout_ms}
        if schema is not None:
            fields["signal_schema"] = schema
        reply = self._pause(fields)
        if reply.get("wait_outcome") == "timed_out":
            return False, None
        return True, reply.get("result")

    def wait_any(self, key: str, branches: Dict[str, Dict[str, Any]], timeout_ms: int) -> Tuple[str, Any]:
        """Wait for the first of several things, recorded under ``key``.

        ``branches`` maps a name to what it waits for: ``{"signal": name}`` (with an
        optional ``"schema"``), ``{"message": True}`` (the run's next message) or
        ``{"event": type}`` (with an optional ``"match"``, as for ``wait_for_event``) or
        ``{"child": spawn_key}`` (a child this step spawned under that key finishing:
        ``{"status", "workflow_id", "output"}``);
        up to 8, each signal or event type once, and ``"timeout"`` is reserved. Returns
        ``(name, value)`` for the first that came, or ``("timeout", None)``. The step
        pauses without holding this worker; later attempts get the recorded answer.
        """
        wire = []
        for name, b in branches.items():
            if b.get("message"):
                wire.append({"name": name, "message": True})
            elif "event" in b:
                wire.append({"name": name, "event": b["event"], "filter": list(b.get("match") or [])})
            elif "child" in b:
                wire.append({"name": name, "child": b["child"]})
            else:
                branch = {"name": name, "signal": b["signal"]}
                if b.get("schema") is not None:
                    branch["schema"] = b["schema"]
                wire.append(branch)
        reply = self._pause({"key": key, "kind": "wait_any", "branches": wire, "timeout_ms": timeout_ms})
        if reply.get("wait_outcome") == "timed_out":
            return "timeout", None
        result = reply.get("result") or {}
        return result.get("name"), result.get("value")

    def wait_for_event(self, key: str, event_type: str, timeout_ms: int,
                       match: Optional[List[Dict[str, Any]]] = None) -> Tuple[bool, Any]:
        """Wait for the next event of ``event_type`` in this run's scope matching ``match``.

        ``match`` is up to 8 conditions on the payload, each a ``"path"`` and one
        operator: ``equals``, ``not_equals``, ``in``, ``not_in`` (lists), ``gt``, ``gte``,
        ``lt``, ``lte`` (numbers or strings), ``exists`` (bool), ``contains`` or
        ``starts_with``, such as ``{"path": ["amount"], "gte": 100}``, or an
        ``{"any_of": [...]}`` / ``{"all_of": [...]}`` group of conditions. Returns ``(True, {"id", "type", "payload"})`` or
        ``(False, None)`` on timeout. Only events published after the wait count.
        """
        reply = self._pause({"key": key, "kind": "event", "event_type": event_type,
                             "filter": list(match or []), "timeout_ms": timeout_ms})
        if reply.get("wait_outcome") == "timed_out":
            return False, None
        return True, reply.get("result")

    def ask(self, key: str, question: Any, answer_schema: Any = None,
            timeout_ms: int = 604_800_000) -> Tuple[bool, Any]:
        """Ask a person a question and wait for the answer, given with
        ``Client.answer`` or ``POST /v1/runs/:run/answers``. ``question`` is any JSON
        shown to whoever answers (the run's ``questions`` lists it); an
        ``answer_schema`` is checked by Loom before an answer is accepted. Returns
        ``(True, answer)``, or ``(False, None)`` after ``timeout_ms`` (default 7 days).
        Questions and answers are not encrypted by a payload codec."""
        fields = {"key": key, "kind": "ask", "question": question, "timeout_ms": timeout_ms}
        if answer_schema is not None:
            fields["answer_schema"] = answer_schema
        reply = self._pause(fields)
        if reply.get("wait_outcome") == "timed_out":
            return False, None
        return True, reply.get("result")

    def patched(self, change_id: str) -> bool:
        """Whether this step runs code patched under ``change_id``, to change code
        while runs are in flight. True the first time a step reaches it, unless an
        earlier attempt already went past this point without the marker (then
        False, so that run keeps its old calls). Recorded: later attempts take the
        same branch."""
        return self._begin({"key": f"patch:{change_id}", "kind": "patch"}).get("result") is True

    def create_waitpoint(self, key: str, signal_name: str) -> Dict[str, str]:
        """Create a waitpoint token for this step's signal ``signal_name``.

        Returns ``{"token", "url"}``. A POST of ``{"value": ...}`` to the URL (no Loom
        credential) delivers that value as the signal, once; then ``wait(key, signal_name, timeout_ms)`` for it.
        Keep the token secret. Later attempts get the same token back.
        """
        token = self._begin({"key": key, "kind": "token", "signal_name": signal_name})["result"]["token"]
        return {"token": token, "url": f"{self._client.url}/v1/waitpoints/{token}"}

    def continue_as_new(self, input: Any = None, key: str = "loom:continue") -> None:
        """Start a run of the same definition with ``input`` and end this handler.

        The successor gets a fresh deadline, journal and limits in the same scope, with
        the same owner and priority; this step completes with ``{"continued_as": id}``.
        Never returns on success.
        """
        reply = self._begin({"key": key, "kind": "continue", "input": input})
        if reply["state"] == "completed":
            raise ContinueAsNew(reply["result"]["workflow_id"])
        raise StepError(key, reply.get("result"))

    def respond(self, key: str, value: Any) -> None:
        """Answer the request that resumed the wait recorded under ``key``.

        A caller's ``Client.send_request`` delivers its request as that wait's signal
        and receives ``value``. A later attempt may repeat the same response.
        """
        self._begin({"key": key, "kind": "respond", "input": value})

    def spawn(self, key: str, name: str, input: Any = None, detached: bool = False) -> str:
        """Start a child run of the definition declared as ``name``; returns its workflow ID.
        With ``detached=True`` it is a top-level run that outlives this one (not joinable)."""
        entry = {"key": key, "kind": "spawn", "child": name, "input": input}
        if detached:
            entry["detached"] = True
        reply = self._begin(entry)
        if reply["state"] == "completed":
            return reply["result"]["workflow_id"]
        raise StepError(key, reply.get("result"))

    def join(self, key: str, spawn_keys: List[str]) -> Dict[str, Any]:
        """Wait for spawned children; returns ``{spawn_key: {"status", "workflow_id", "output"}}``."""
        return self._pause({"key": key, "kind": "join", "keys": list(spawn_keys)}).get("result")

    def map(self, key: str, items: Sequence[Any], fn: Callable[..., Any], effect: str = "read_only",
            concurrency: int = 8, settle: bool = False, fail_fast: bool = False, **options: Any) -> List[Any]:
        """Run ``fn(item)`` (or ``fn(item, idempotency_key)``) for every item as its own
        journaled call ``key/0``, ``key/1``, ..., at most ``concurrency`` (1-64) at once,
        and return the results in order. Each item is the call's recorded input, so a
        changed list is a journal divergence; completed items are not run again on a
        later attempt. ``options`` are ``step`` options (``retry``, ``output_schema``,
        ``cache``, ...). At most 256 items.

        Failures: by default the first failure (by index) is raised once the running
        calls have finished. With ``settle=True`` every item's outcome is returned
        instead, ``{"ok": True, "value": v}`` or ``{"ok": False, "error": result}`` for a
        recorded failure (``StepError``); an exception that is not recorded (it fails
        the attempt) is still raised. With ``fail_fast=True`` no new call starts after
        a failure; calls already running finish and are recorded, and items never
        started are ``{"ok": False, "skipped": True}`` (which ones depends on timing).
        A call that ends the attempt (a long retry backoff, a paused run) ends it first.
        """
        items = list(items)
        if len(items) > 256:
            raise ValueError("map takes at most 256 items")
        two = _takes_two(fn)

        def call(index: int) -> Callable[[], Any]:
            item = items[index]
            body = (lambda k: fn(item, k)) if two else (lambda: fn(item))
            return lambda: self.step(f"{key}/{index}", effect, body, input=item, **options)

        return self._concurrently([call(i) for i in range(len(items))], concurrency, settle, fail_fast)

    def parallel(self, calls: Dict[str, Callable[..., Any]], effect: str = "read_only",
                 concurrency: int = 8, settle: bool = False, fail_fast: bool = False,
                 **options: Any) -> Dict[str, Any]:
        """Run different journaled calls at once, ``{key: fn}``, at most ``concurrency``
        (1-64) at a time; returns ``{key: result}`` (or outcomes with ``settle``).
        Failures, ``settle`` and ``fail_fast`` work as for ``map``."""
        keys = list(calls)
        thunks = [(lambda k=k: self.step(k, effect, calls[k], **options)) for k in keys]
        return dict(zip(keys, self._concurrently(thunks, concurrency, settle, fail_fast)))

    def fan_out(self, key: str, name: str, inputs: Sequence[Any]) -> List[Dict[str, Any]]:
        """Start one child run of the declared definition ``name`` per input (spawn keys
        ``key/0``, ``key/1``, ...) and wait for them all; returns each child's
        ``{"status", "workflow_id", "output"}`` in input order. At most 64 children (and
        the step's ``spawn.max_children``)."""
        inputs = list(inputs)
        if not 1 <= len(inputs) <= 64:
            raise ValueError("fan_out takes 1 to 64 inputs")
        keys = [f"{key}/{i}" for i in range(len(inputs))]
        for spawn_key, child_input in zip(keys, inputs):
            self.spawn(spawn_key, name, child_input)
        joined = self.join(f"{key}/join", keys)
        return [joined[k] for k in keys]

    def _concurrently(self, thunks: List[Callable[[], Any]], concurrency: int, settle: bool = False,
                      fail_fast: bool = False) -> List[Any]:
        if not 1 <= concurrency <= 64:
            raise ValueError("concurrency is 1 to 64")
        # Each outcome: ("ok", value), ("error", exception) or ("skipped", None).
        outcomes: List[Tuple[str, Any]] = [("skipped", None)] * len(thunks)
        lock = threading.Lock()
        state = {"next": 0, "failed": False}

        def lane() -> None:
            while True:
                with lock:
                    if state["next"] >= len(thunks) or (fail_fast and state["failed"]):
                        return
                    index = state["next"]
                    state["next"] += 1
                try:
                    outcome = ("ok", thunks[index]())
                except BaseException as error:  # noqa: BLE001 - reported below, in order
                    outcome = ("error", error)
                    with lock:
                        state["failed"] = True
                outcomes[index] = outcome

        lanes = [threading.Thread(target=lane, daemon=True) for _ in range(min(concurrency, len(thunks)))]
        for t in lanes:
            t.start()
        for t in lanes:
            t.join()
        errors = [value for kind, value in outcomes if kind == "error"]
        # Control flow (Yield and the like) ends the attempt before any call's failure.
        control = [e for e in errors if not isinstance(e, Exception)]
        if control:
            raise control[0]
        if not settle:
            if errors:
                raise errors[0]
            return [value for _, value in outcomes]
        # A failure the journal did not record fails the attempt, even when settling.
        unrecorded = [e for e in errors if not isinstance(e, StepError)]
        if unrecorded:
            raise unrecorded[0]
        return [{"ok": True, "value": value} if kind == "ok" else
                {"ok": False, "error": value.result} if kind == "error" else
                {"ok": False, "skipped": True} for kind, value in outcomes]

    def _guarded(self, fields: Dict[str, Any], breaker: str, wait_ms: int) -> Dict[str, Any]:
        """An open circuit breaker answers ``retry`` (wait here, then ask again within
        ``wait_ms``) or ``yield`` (end the attempt; the step resumes and asks again)."""
        until = time.monotonic() + wait_ms / 1000
        while True:
            wait = max(0, min(60_000, int((until - time.monotonic()) * 1000)))
            reply = self._pause({**fields, "circuit_breaker": breaker, "wait_ms": wait})
            if reply["state"] != "retry":
                return reply
            if self.cancelled.wait(reply["retry_after_ms"] / 1000):
                raise LoomError(0, "cancelled")

    def _pause(self, fields: Dict[str, Any]) -> Dict[str, Any]:
        reply = self._begin(fields)
        if reply["state"] == "yield":
            raise Yield(fields["key"])
        return reply


def _takes_two(fn: Callable[..., Any]) -> bool:
    """Whether ``fn`` takes the item and the idempotency key (``map``)."""
    try:
        params = [p for p in inspect.signature(fn).parameters.values()
                  if p.kind in (p.POSITIONAL_ONLY, p.POSITIONAL_OR_KEYWORD) and p.default is p.empty]
    except (TypeError, ValueError):
        return False
    return len(params) == 2


def _retry_after_ms(error: BaseException) -> Optional[int]:
    """The least a failed call's error asks to wait, or None: its ``retry_after_ms``,
    else the ``Retry-After`` header of the HTTP response it carries."""
    try:
        asked = getattr(error, "retry_after_ms", None)
        if asked is None:
            headers = getattr(getattr(error, "response", None), "headers", None)
            if headers is None:
                headers = getattr(error, "headers", None)
            asked = _header_ms(headers)
        if asked is None or isinstance(asked, bool) or not asked > 0:
            return None
        return math.ceil(min(asked, 86_400_000))
    except Exception:  # any library's error object: what it says is only a hint
        return None


def _header_ms(headers: Any) -> Optional[float]:
    if headers is None:
        return None
    exact = headers.get("retry-after-ms") or headers.get("Retry-After-Ms")
    if exact:
        return float(exact)
    value = headers.get("retry-after") or headers.get("Retry-After")
    if not value:
        return None
    try:
        return float(value) * 1000
    except ValueError:
        return (email.utils.parsedate_to_datetime(value).timestamp() - time.time()) * 1000


def _takes_argument(fn: Callable[..., Any]) -> bool:
    try:
        params = [p for p in inspect.signature(fn).parameters.values()
                  if p.kind in (p.POSITIONAL_ONLY, p.POSITIONAL_OR_KEYWORD) and p.default is p.empty]
    except (TypeError, ValueError):
        return False
    return len(params) == 1


class StepFailure(Exception):
    """Raise inside a ``step`` function to record a definite failure with ``result``."""

    def __init__(self, result: Any = None):
        super().__init__(result)
        self.result = result


__all__ = ["Context", "Yield", "Failed", "StepError", "StepFailure", "LoomError"]
