"""HTTP transport for the Loom worker protocol (standard library only)."""

from __future__ import annotations

import json
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any, Callable, Optional, Union


class LoomError(Exception):
    """A request Loom answered with an error. ``code`` is Loom's error code."""

    def __init__(self, status: int, code: Optional[str], body: Any = None):
        super().__init__(f"Loom returned {status}: {code}")
        self.status = status
        self.code = code
        self.body = body


class TransportError(Exception):
    """No reply was received. The request may or may not have been applied."""


class Client:
    """Authenticated JSON client for one Loom service URL.

    ``token`` is a string or a zero-argument callable returning the current token,
    so credentials can rotate. Every worker route replays exactly, so a request whose
    reply was lost is retried with the same body up to ``retries`` times.
    """

    def __init__(self, url: str, token: Union[str, Callable[[], str]], timeout: float = 10.0,
                 retries: int = 3, codec: Any = None):
        self.url = url.rstrip("/")
        self._token = token
        self.timeout = timeout
        self.retries = retries
        # Payload encryption for application calls: send_message values go out
        # encrypted and follow() decrypts stream data. Encrypt run inputs with
        # codec.encode before submitting and decrypt runs read with codec.decode.
        self.codec = codec

    def token(self) -> str:
        return self._token() if callable(self._token) else self._token

    def request(self, method: str, path: str, body: Optional[dict] = None,
                timeout: Optional[float] = None) -> Any:
        data = None if body is None else json.dumps(body).encode("utf-8")
        last: Optional[Exception] = None
        for attempt in range(self.retries + 1):
            req = urllib.request.Request(self.url + path, data=data, method=method)
            req.add_header("authorization", "Bearer " + self.token())
            req.add_header("accept", "application/json")
            if data is not None:
                req.add_header("content-type", "application/json")
            try:
                with urllib.request.urlopen(req, timeout=timeout or self.timeout) as resp:
                    raw = resp.read()
                    return json.loads(raw) if raw else None
            except urllib.error.HTTPError as err:
                raw = err.read()
                try:
                    payload = json.loads(raw) if raw else None
                except ValueError:
                    payload = None
                code = (payload or {}).get("error", {}).get("code") if isinstance(payload, dict) else None
                raise LoomError(err.code, code, payload) from None
            except (urllib.error.URLError, TimeoutError, ConnectionError, OSError) as err:
                last = err
                time.sleep(min(0.2 * (2 ** attempt), 2.0))
        raise TransportError(str(last))

    def follow(self, run_id: str, after: int = 0, wait_ms: int = 20000, limit: int = 100):
        """Yield a run's stream entries in order until the run finishes.

        Uses an application credential. Each entry has ``sequence``, ``channel``,
        ``data``, ``step_id``, ``attempt_id`` and ``at_unix_ms``; resume after a
        disconnect by passing the last ``sequence`` seen as ``after``. Read the run
        itself for its final result.
        """
        while True:
            page = self.get(f"/v1/runs/{run_id}/stream?after={after}&limit={limit}&wait_ms={wait_ms}")
            for entry in page["entries"]:
                if self.codec is not None:
                    entry = {**entry, "data": self.codec.decode(entry.get("data"))}
                yield entry
            after = page["next_after"]
            if page["complete"]:
                return

    def advance_time(self, ms: int) -> Any:
        """Development server only (``mix loom.serve``): move the virtual clock
        forward by ``ms``; every sleep, timeout and deadline that becomes due fires."""
        return self.post("/v1/dev/time/advance", {"ms": ms})

    def skip_time(self) -> Any:
        """Development server only: jump the virtual clock to the next timer."""
        return self.post("/v1/dev/time/skip", {})

    def inject_fault(self, fault: dict) -> Any:
        """Development server only: inject a fault, such as ``{"kind": "crash", "key":
        "charge", "at": "after_call"}`` (see ``Loom.Testing.inject_fault``). Kinds: crash
        (at before_call, after_call or after_commit of a journaled call), outcome
        (uncertain or failed), lose_lease and partition (duration_ms); attempt, times,
        step and workflow_id narrow it."""
        return self.post("/v1/dev/faults", fault)

    def faults(self) -> Any:
        """Development server only: the injected faults, each with how often it fired."""
        return self.get("/v1/dev/faults")

    def clear_faults(self) -> Any:
        """Development server only: remove every injected fault."""
        return self.post("/v1/dev/faults/clear", {})

    def get_run(self, run_id: str) -> Any:
        """The run's projection: status, steps, outputs and metadata."""
        return self.get(f"/v1/runs/{urllib.parse.quote(run_id, safe='')}")

    def list_runs(self, where: Optional[list] = None, **query: Any) -> Any:
        """One page of runs. ``where`` holds up to 8 search conditions on the run's
        ``metadata`` or ``input``, e.g. ``[{"path": ["metadata", "customer"],
        "equals": "acme"}]``; other filters (``status``, ``tag``, ``limit``,
        ``order``, ``cursor``...) pass through as query parameters."""
        params = [(k, str(v).lower() if isinstance(v, bool) else str(v)) for k, v in query.items() if v is not None]
        if where is not None:
            params.append(("where", json.dumps(where, separators=(",", ":"))))
        qs = urllib.parse.urlencode(params)
        return self.get("/v1/runs" + (f"?{qs}" if qs else ""))

    def update_metadata(self, run_id: str, updates: list) -> Any:
        """Set or delete a run's metadata keys (``[{"op": "set", "key": k, "value": v}]``)."""
        return self.post(f"/v1/runs/{urllib.parse.quote(run_id, safe='')}/metadata", {"updates": updates})

    def pause(self, run_id: str, command_id: str, reason: str) -> Any:
        """Pause a run: no new attempt starts and a running journaled step stops at
        its next call. Raises LoomError ``run_paused`` if it already is."""
        return self.post(f"/v1/runs/{urllib.parse.quote(run_id, safe='')}/pause",
                         {"command_id": command_id, "reason": reason})

    def unpause(self, run_id: str, command_id: str, reason: str) -> Any:
        """Unpause a paused run; its steps resume without repeating recorded calls."""
        return self.post(f"/v1/runs/{urllib.parse.quote(run_id, safe='')}/unpause",
                         {"command_id": command_id, "reason": reason})

    def bulk_select(self, command_id: str, operation: str, selection: dict, reason: str,
                    **options: Any) -> Any:
        """Act on the runs a search selects, in a bounded batch. ``operation`` is
        ``cancel``, ``pause``, ``unpause``, ``resume``, ``retry``, ``rewind`` or
        ``message``; ``selection`` takes the list filters (``status``, ``name``,
        ``tag``, ``search``, ``where``, the creation time range), at least one.
        ``options``: ``limit`` (default 100, at most 1000), ``step_id`` and
        ``journal`` for rewind, ``value`` for message. Returns the batch view;
        call again with the same arguments while its status is ``pending``."""
        body = {"command_id": command_id, "operation": operation, "selection": selection,
                "reason": reason, **{k: v for k, v in options.items() if v is not None}}
        return self.post("/v1/bulk/select", body)

    def bulk_preview(self, operation: str, selection: dict, limit: Optional[int] = None) -> Any:
        """What ``bulk_select`` would act on, without acting: the matched and
        eligible counts and the first runs it would take."""
        body = {"operation": operation, "selection": selection}
        if limit is not None:
            body["limit"] = limit
        return self.post("/v1/bulk/preview", body)

    def bulk_result(self, command_id: str) -> Any:
        """A bulk command's per-run results."""
        return self.get(f"/v1/bulk-commands/{urllib.parse.quote(command_id, safe='')}")

    def send_message(self, run_id: str, message_id: str, value: Any) -> Any:
        """Send a message to a run's inbox; it queues until a step receives it."""
        if self.codec is not None:
            value = self.codec.encode(value)
        return self.post(f"/v1/runs/{urllib.parse.quote(run_id, safe='')}/messages",
                         {"message_id": message_id, "value": value})

    def rate_limits(self) -> dict:
        """The instance's shared rate limiters and their busiest buckets: ``{"limiters":
        [{"name", "limit", "period_ms", "partition", "max_keys", "active_keys",
        "buckets": [{"key", "available", "full_in_ms"}]}]}``."""
        return self.get("/v1/rate-limits")

    def query(self, run_id: str, name: str, args: Any = None, timeout_ms: Optional[int] = None) -> Any:
        """Ask the code of the run's running step (``ctx.on_query(name)``); returns the
        answer. Raises ``LoomError`` with ``query_unavailable``, ``unknown_query``,
        ``query_failed`` or ``query_timeout``. Nothing is recorded."""
        if self.codec is not None:
            args = self.codec.encode(args)
        body: dict = {"name": name, "args": args}
        if timeout_ms:
            body["timeout_ms"] = timeout_ms
        reply = self.post(f"/v1/runs/{urllib.parse.quote(run_id, safe='')}/queries", body)
        result = reply.get("result")
        return self.codec.decode(result) if self.codec is not None else result

    def message_with_start(self, key: str, workflow: str, version: str, input: Any, message_id: str,
                           value: Any, host_run_id: Optional[str] = None, **submit: Any) -> Any:
        """Message the active run started under ``key``, or start it (``workflow``,
        ``version``, ``input`` and optional submit fields such as ``tags``) and queue
        the message (signal-with-start on the inbox). Returns ``workflow_id``,
        ``generation``, ``started`` and ``sequence``."""
        if self.codec is not None:
            input, value = self.codec.encode(input), self.codec.encode(value)
        return self.post("/v1/runs/message-with-start", {
            **submit, "key": key, "workflow": workflow, "version": version, "input": input,
            "host_run_id": host_run_id or key, "message_id": message_id, "value": value})

    def rewind(self, run_id: str, step_id: str, command_id: str, host_run_id: Optional[str] = None,
               journal: str = "reuse", step_inputs: Optional[dict] = None) -> Any:
        """Run a finished run again from ``step_id``: that step and every step after
        it run again, the others keep their recorded results. With ``journal="reuse"``
        recorded calls whose input is unchanged are reused; ``"fresh"`` runs them all.
        ``step_inputs`` (``{step_id: input}``) corrects steps' inputs; each corrected
        step runs again too, with what depends on it.
        Returns the new ``workflow_id`` with ``reused_steps`` and ``rerun_steps``."""
        body = {"command_id": command_id, "step_id": step_id, "journal": journal}
        if host_run_id is not None:
            body["host_run_id"] = host_run_id
        if step_inputs:
            body["step_inputs"] = [{"step_id": k, "input": v} for k, v in step_inputs.items()]
        return self.post(f"/v1/runs/{urllib.parse.quote(run_id, safe='')}/rewind", body)

    def send_request(self, run_id: str, step_id: str, name: str, value: Any, request_id: str,
                     timeout_ms: int = 30000) -> Any:
        """Send a synchronous request to a step waiting in code; returns its response.

        Retrying the same ``request_id`` returns the same response. Raises ``LoomError``
        with ``request_not_accepted`` if the step is not waiting for ``name`` and
        ``request_timeout`` (504) if it did not answer in time.
        """
        reply = self.post(f"/v1/runs/{run_id}/requests", {"request_id": request_id, "step_id": step_id,
                                                          "name": name, "value": value, "timeout_ms": timeout_ms})
        return reply["response"]

    def post(self, path: str, body: dict, timeout: Optional[float] = None) -> Any:
        return self.request("POST", path, body, timeout)

    def get(self, path: str) -> Any:
        return self.request("GET", path)
