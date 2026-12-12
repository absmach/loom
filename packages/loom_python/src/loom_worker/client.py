# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""HTTP transport for the Loom worker protocol (standard library only)."""

from __future__ import annotations

import json
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any, Callable, Dict, List, Optional, Union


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
                if attempt < self.retries:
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

    def skip_time(self, workflow_id: Optional[str] = None) -> Any:
        """Development server only: jump the virtual clock to the next timer
        (``skipped`` says whether there was one). With ``workflow_id``, only while
        that run waits on time alone (a sleep, backoff or refill), so a wait for a
        signal, answer or approval is never timed out."""
        return self.post("/v1/dev/time/skip", {"workflow_id": workflow_id} if workflow_id else {})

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

    # --- Runs ---------------------------------------------------------------

    def submit(self, command_id: str, workflow: str, version: str, input: Any = None,
               host_run_id: Optional[str] = None, **options: Any) -> str:
        """Start a run of a workflow the server serves; returns its ``workflow_id``.

        The ``command_id`` makes it idempotent: the same command returns the same
        run. ``options``: ``priority``, ``tags``, ``session``, ``ttl_ms``,
        ``idempotency_window_ms``, ``start_at_unix_ms`` or ``delay_ms``,
        ``expected_definition_digest``, ``breakpoints``."""
        return self.post("/v1/runs", self._submission(command_id, workflow, version, input,
                                                      host_run_id, options))["workflow_id"]

    def submit_many(self, runs: list) -> list:
        """Submit 1..100 runs (each a dict with the ``submit`` fields); returns one
        result per run, in order: ``{"status": "accepted", "workflow_id"}`` or
        ``{"status": "rejected", "error"}``."""
        body = [self._submission(r["command_id"], r["workflow"], r["version"], r.get("input"),
                                 r.get("host_run_id"),
                                 {k: v for k, v in r.items()
                                  if k not in ("command_id", "workflow", "version", "input", "host_run_id")})
                for r in runs]
        return self.post("/v1/runs/bulk", {"runs": body})["runs"]

    def _submission(self, command_id, workflow, version, input, host_run_id, options) -> dict:
        body = {"command_id": command_id, "workflow": workflow, "version": version,
                "host_run_id": host_run_id or command_id, "input": self._encode(input)}
        body.update({k: v for k, v in options.items() if v is not None})
        return body

    def get_run(self, run_id: str) -> Any:
        """The run's projection: status, steps, outputs and metadata."""
        return self._decode(self.get(f"/v1/runs/{self._id(run_id)}"))

    def wait_for(self, run_id: str, statuses: tuple = ("completed", "failed", "cancelled", "rejected"),
                 timeout: float = 60.0, interval: float = 0.25) -> Any:
        """Read the run until its status is one of ``statuses`` (by default, finished)
        and return it; raises ``TimeoutError`` after ``timeout`` seconds."""
        deadline = time.monotonic() + timeout
        while True:
            run = self.get_run(run_id)
            if run["status"] in statuses:
                return run
            if time.monotonic() >= deadline:
                raise TimeoutError(f"run {run_id} is still {run['status']}")
            time.sleep(interval)

    def events(self, run_id: str, after_sequence: int = 0, limit: int = 100,
               types: Optional[list] = None) -> Any:
        """One page of the run's events: ``{"events", "next_cursor", "has_more"}``."""
        params = [("after_sequence", str(after_sequence)), ("limit", str(limit))]
        if types:
            params.append(("types", json.dumps(types)))
        return self.get(f"/v1/runs/{self._id(run_id)}/events?{urllib.parse.urlencode(params)}")

    def journal(self, run_id: str, step_id: str) -> Any:
        """A journaled step's recorded calls, sleeps, waits and markers."""
        return self._decode(self.get(f"/v1/runs/{self._id(run_id)}/steps/{self._id(step_id)}/journal"))

    def cancel(self, run_id: str, command_id: str, reason: str,
               expected_revision: Optional[int] = None) -> Any:
        """Cancel a run. Without ``expected_revision`` it acts on the current revision."""
        return self._revised(run_id, "cancel", {"command_id": command_id, "reason": reason},
                             expected_revision)

    def resume(self, run_id: str, command_id: str, expected_revision: Optional[int] = None) -> Any:
        """Resume a suspended run (after its uncertain effects are settled)."""
        return self._revised(run_id, "resume", {"command_id": command_id}, expected_revision)

    def signal(self, run_id: str, step_id: str, signal_name: str, value: Any, command_id: str,
               expected_revision: Optional[int] = None, wait_ms: int = 10_000,
               wait_key: Optional[str] = None) -> Any:
        """Deliver a signal to a step waiting for it (a wait step or ``ctx.wait``).
        Without ``expected_revision`` it acts on the current revision. One that comes
        before its step waits is held until the step does, for up to ``wait_ms``
        (at most 60000; 0 answers at once). Refusals (``LoomError.code``):
        ``signal_not_waiting`` (not waiting yet: try again later), ``wait_closed`` (the
        wait is over), ``workflow_not_active`` (the run is not active); each body's
        ``error`` carries ``run_status``, ``revision`` and ``step_status``. ``wait_key``
        names the journaled wait it is for, when code waits for a signal more than once."""
        body = {"command_id": command_id, "step_id": step_id, "signal_name": signal_name,
                "value": self._encode(value), "wait_ms": wait_ms}
        if wait_key is not None:
            body["wait_key"] = wait_key
        return self._revised(run_id, "signals", body, expected_revision, timeout=self.timeout + wait_ms / 1000)

    def _revised(self, run_id: str, action: str, body: dict, given: Optional[int],
                 timeout: Optional[float] = None) -> Any:
        """A command naming a revision. Given one, a stale revision is the caller's
        to handle; otherwise the current one is read, and read again if the run moved
        on before the command arrived (a step's own progress)."""
        path = f"/v1/runs/{self._id(run_id)}/{action}"
        if given is not None:
            return self.post(path, {**body, "expected_revision": given}, timeout)
        for attempt in range(5):
            try:
                return self.post(path, {**body, "expected_revision": self.get_run(run_id)["revision"]}, timeout)
            except LoomError as error:
                if error.code != "stale_revision" or attempt == 4:
                    raise
                time.sleep(0.05 * (attempt + 1))

    def replay(self, run_id: str, command_id: str, input: Any = ..., host_run_id: Optional[str] = None) -> Any:
        """Run a recorded run's definition again as a new run, with its input or ``input``."""
        body: Dict[str, Any] = {"command_id": command_id}
        if input is not ...:
            body["input"] = self._encode(input)
        if host_run_id is not None:
            body["host_run_id"] = host_run_id
        return self.post(f"/v1/runs/{self._id(run_id)}/replay", body)

    def create_read_token(self, run_id: str, ttl_seconds: Optional[int] = None) -> Any:
        """A token that reads only this run and its stream, for a browser:
        ``{"token", "workflow_id", "expires_at_unix_ms"}``."""
        return self.post(f"/v1/runs/{self._id(run_id)}/read-tokens",
                         {"ttl_seconds": ttl_seconds} if ttl_seconds else {})

    def complete_waitpoint(self, token: str, value: Any = None, wait_ms: int = 10_000) -> Any:
        """Deliver ``value`` to the step that created the waitpoint ``token``; held
        until the step waits, for up to ``wait_ms``."""
        return self.post(f"/v1/waitpoints/{self._id(token)}", {"value": self._encode(value), "wait_ms": wait_ms},
                         timeout=self.timeout + wait_ms / 1000)

    # Schedules -------------------------------------------------------------

    def create_schedule(self, schedule_id: str, workflow: str, version: str, command_id: str,
                        input: Any = None, *, cron: Optional[str] = None, interval_ms: Optional[int] = None,
                        once: bool = False, timezone: str = "UTC", start_at_unix_ms: Optional[int] = None,
                        misfire: str = "skip", misfire_grace_ms: int = 60_000, overlap: Optional[str] = None,
                        enabled: bool = False, reason: str = "created by the Python client") -> Any:
        """Create a schedule that starts runs of a workflow the server serves: exactly
        one of ``cron`` (in ``timezone``), ``interval_ms`` or ``once`` (at
        ``start_at_unix_ms``, UTC). ``start_at_unix_ms`` defaults to now; ``misfire``
        (``skip`` or ``coalesce``) and ``misfire_grace_ms`` decide what happens to
        slots missed while Loom was down; ``overlap`` is ``allow``, ``forbid``,
        ``buffer_one`` or ``cancel_other``. Like every new schedule it starts paused
        unless ``enabled=True`` (``set_schedule`` enables it later); ``trigger_schedule``
        works either way. The same ``command_id`` returns the same receipt."""
        if sum(x is not None and x is not False for x in (cron, interval_ms, once or None)) != 1:
            raise ValueError("give exactly one of cron, interval_ms and once")
        body: Dict[str, Any] = {
            "command_id": command_id, "schedule_id": schedule_id, "workflow": workflow, "version": version,
            "input": self._encode(input), "reason": reason, "timezone": timezone, "misfire": misfire,
            "misfire_grace_ms": misfire_grace_ms, "enabled": enabled,
            "start_at_unix_ms": start_at_unix_ms if start_at_unix_ms is not None else int(time.time() * 1000)}
        if cron is not None:
            body["cron"] = cron
        if interval_ms is not None:
            body["interval_ms"] = interval_ms
        if once:
            body["once"] = True
        if overlap is not None:
            body["overlap"] = overlap
        return self.post("/v1/schedules", body)

    def schedules(self, after_id: Optional[str] = None, limit: int = 100) -> Any:
        """One page of the schedules this credential may read: ``{"schedules", ...}``."""
        query = [("limit", str(limit))] + ([("after_id", after_id)] if after_id else [])
        return self.get("/v1/schedules?" + urllib.parse.urlencode(query))

    def schedule(self, schedule_id: str) -> Any:
        """A schedule: its rule, ``enabled``, ``revision``, next due time and pending occurrence."""
        return self.get(f"/v1/schedules/{self._id(schedule_id)}")

    def set_schedule(self, schedule_id: str, enabled: bool, reason: str, command_id: str,
                     expected_revision: Optional[int] = None) -> Any:
        """Enable or pause a schedule. Without ``expected_revision`` it acts on the current one."""
        return self._revised_object(f"/v1/schedules/{self._id(schedule_id)}", "set",
                                    {"command_id": command_id, "enabled": enabled, "reason": reason},
                                    expected_revision)

    def trigger_schedule(self, schedule_id: str, reason: str, command_id: str,
                         expected_revision: Optional[int] = None) -> Any:
        """Start one run of the schedule now, outside its rule."""
        return self._revised_object(f"/v1/schedules/{self._id(schedule_id)}", "trigger",
                                    {"command_id": command_id, "reason": reason}, expected_revision)

    def backfill_schedule(self, schedule_id: str, start_at_unix_ms: int, end_before_unix_ms: int, reason: str,
                          command_id: str, expected_revision: Optional[int] = None) -> Any:
        """Run every slot of the schedule in ``[start_at_unix_ms, end_before_unix_ms)``."""
        return self._revised_object(f"/v1/schedules/{self._id(schedule_id)}", "backfill",
                                    {"command_id": command_id, "start_at_unix_ms": start_at_unix_ms,
                                     "end_before_unix_ms": end_before_unix_ms, "reason": reason},
                                    expected_revision)

    def schedule_history(self, schedule_id: str, after_sequence: int = 0, limit: int = 100) -> Any:
        """The schedule's occurrences: which slots ran, were skipped or are pending."""
        query = urllib.parse.urlencode([("after_sequence", str(after_sequence)), ("limit", str(limit))])
        return self.get(f"/v1/schedules/{self._id(schedule_id)}/history?{query}")

    def schedule_result(self, command_id: str) -> Any:
        """The receipt of an earlier schedule command."""
        return self.get(f"/v1/schedule-commands/{self._id(command_id)}")

    def scheduled_runs(self, **query: Any) -> Any:
        """Runs started by schedules, newest first (discovery query: ``limit``, ``cursor``, ...)."""
        pairs = [(k, str(v)) for k, v in query.items() if v is not None]
        return self.get("/v1/scheduled-runs" + ("?" + urllib.parse.urlencode(pairs) if pairs else ""))

    # Event triggers ----------------------------------------------------------

    def create_event_trigger(self, trigger_id: str, event_type: str, workflow: str, version: str, command_id: str,
                             input: Any = None, match: Optional[List[Dict[str, Any]]] = None,
                             batch: Optional[Dict[str, Any]] = None, enabled: bool = True,
                             reason: str = "created by the Python client") -> Any:
        """Start a run of a workflow for every published event of ``event_type`` whose
        payload matches every condition in ``match`` (as for ``wait_for_event``).
        ``batch`` (``{"max_size", "timeout_ms", "key"}``) starts one run per batch of
        events instead."""
        body: Dict[str, Any] = {"command_id": command_id, "trigger_id": trigger_id, "event_type": event_type,
                                "workflow": workflow, "version": version, "input": self._encode(input),
                                "enabled": enabled, "reason": reason}
        if match:
            body["filter"] = list(match)
        if batch:
            body["batch"] = dict(batch)
        return self.post("/v1/event-triggers", body)

    def event_triggers(self) -> Any:
        """The event triggers this credential may read: ``{"event_triggers": [...]}``."""
        return self.get("/v1/event-triggers")

    def event_trigger(self, trigger_id: str) -> Any:
        return self.get(f"/v1/event-triggers/{self._id(trigger_id)}")

    def set_event_trigger(self, trigger_id: str, enabled: bool, reason: str, command_id: str,
                          expected_revision: Optional[int] = None) -> Any:
        """Enable or disable an event trigger. Without ``expected_revision`` it acts on the current one."""
        return self._revised_object(f"/v1/event-triggers/{self._id(trigger_id)}", "set",
                                    {"command_id": command_id, "enabled": enabled, "reason": reason},
                                    expected_revision)

    def _revised_object(self, path: str, action: str, body: dict, given: Optional[int]) -> Any:
        """A command on a schedule or trigger naming its revision: the given one, or
        the current one, read again if another command moved it meanwhile."""
        if given is not None:
            return self.post(f"{path}/{action}", {**body, "expected_revision": given})
        for attempt in range(5):
            try:
                return self.post(f"{path}/{action}", {**body, "expected_revision": self.get(path)["revision"]})
            except LoomError as error:
                if error.code != "stale_revision" or attempt == 4:
                    raise
                time.sleep(0.05 * (attempt + 1))

    def publish_event(self, event_id: str, type: str, payload: Any) -> Any:
        """Publish an event: it starts matching triggers' runs and wakes matching
        waits. The ``event_id`` makes a resend harmless."""
        return self.post("/v1/events", {"event_id": event_id, "type": type, "payload": payload})

    def _encode(self, value: Any) -> Any:
        return self.codec.encode(value) if self.codec is not None else value

    def _decode(self, value: Any) -> Any:
        return self.codec.decode(value) if self.codec is not None else value

    @staticmethod
    def _id(value: str) -> str:
        return urllib.parse.quote(value, safe="")

    def list_runs(self, where: Optional[list] = None, **query: Any) -> Any:
        """One page of runs. ``where`` holds up to 8 search conditions on the run's
        ``metadata`` or ``input``, e.g. ``[{"path": ["metadata", "customer"],
        "equals": "acme"}]``; other filters (``status``, ``tag``, ``limit``,
        ``order``, ``cursor``...) pass through as query parameters."""
        params = [(k, str(v).lower() if isinstance(v, bool) else str(v)) for k, v in query.items() if v is not None]
        if where is not None:
            params.append(("where", json.dumps(where, separators=(",", ":"))))
        qs = urllib.parse.urlencode(params)
        return self._decode(self.get("/v1/runs" + (f"?{qs}" if qs else "")))

    def update_metadata(self, run_id: str, updates: list) -> Any:
        """Set or delete a run's metadata keys (``[{"op": "set", "key": k, "value": v}]``)."""
        return self.post(f"/v1/runs/{urllib.parse.quote(run_id, safe='')}/metadata", {"updates": updates})

    def pause(self, run_id: str, command_id: str, reason: str) -> Any:
        """Pause a run: no new attempt starts and a running journaled step stops at
        its next call. Raises LoomError ``run_paused`` if it already is."""
        return self.post(f"/v1/runs/{urllib.parse.quote(run_id, safe='')}/pause",
                         {"command_id": command_id, "reason": reason})

    def answer(self, run_id: str, step_id: str, answer: Any, command_id: str,
               key: Optional[str] = None) -> Any:
        """Answer a question a journaled step asked with ``ctx.ask``. ``key`` names
        the question when given; the answer must satisfy its answer schema
        (LoomError ``answer_schema_mismatch``) and is sent as is, not through the
        payload codec. LoomError ``question_not_waiting`` if none is open."""
        body = {"command_id": command_id, "step_id": step_id, "answer": answer}
        if key is not None:
            body["key"] = key
        return self.post(f"/v1/runs/{self._id(run_id)}/answers", body)

    def resolve_step(self, run_id: str, step_id: str, outcome: str, reason: str, command_id: str,
                     output: Any = None) -> Any:
        """Complete (``outcome="completed"``, with ``output``) or skip
        (``"skipped"``) a step that waits with no attempt running; its dependents
        proceed. In a suspended run, states what happened to a step whose
        attempt is uncertain: ``"completed"`` (with ``output``) or ``"failed"``.
        After the run ended, the same settles the step's uncertain attempt
        alone, releasing its outstanding-operation slot.
        Raises LoomError ``step_not_resolvable`` otherwise."""
        body = {"command_id": command_id, "step_id": step_id, "outcome": outcome, "reason": reason}
        if outcome == "completed":
            body["output"] = self._encode(output)
        return self.post(f"/v1/runs/{self._id(run_id)}/resolve-step", body)

    def score_run(self, run_id: str, score_id: str, name: str, value: float, comment: Optional[str] = None) -> Any:
        """Score a run's result, in any status; ``score_id`` deduplicates."""
        body: Dict[str, Any] = {"score_id": score_id, "name": name, "value": value}
        if comment is not None:
            body["comment"] = comment
        return self.post(f"/v1/runs/{self._id(run_id)}/scores", body)

    def score_summary(self, workflow: Optional[str] = None, worker_build: Optional[str] = None,
                      name: Optional[str] = None) -> Any:
        """Average scores per workflow, worker build and score name: ``{"scores": [...]}``."""
        query = urllib.parse.urlencode({k: v for k, v in {"workflow": workflow, "worker_build": worker_build,
                                                          "name": name}.items() if v is not None})
        return self.get("/v1/scores" + (f"?{query}" if query else ""))

    def set_breakpoints(self, run_id: str, breakpoints: list, command_id: str) -> Any:
        """Replace the run's breakpoints, where it pauses by itself:
        ``[{"step_id": "publish"}, {"step_id": "agent", "key_prefix": "tool/refund/"}]``
        (``[]`` clears them). ``submit(..., breakpoints=[...])`` sets them from the start."""
        return self.post(f"/v1/runs/{self._id(run_id)}/breakpoints",
                         {"command_id": command_id, "breakpoints": breakpoints})

    def reschedule_timer(self, run_id: str, step_id: str, reason: str, command_id: str,
                         wake_at_unix_ms: Optional[int] = None, delay_ms: Optional[int] = None) -> Any:
        """Move the timer of a step that sleeps or waits: give ``wake_at_unix_ms`` or
        ``delay_ms`` (0: now). Clamped to between now and the run's deadline; returns
        ``deadline_unix_ms``. Raises LoomError ``step_not_waiting`` for a step without one."""
        body: Dict[str, Any] = {"command_id": command_id, "step_id": step_id, "reason": reason}
        if wake_at_unix_ms is not None:
            body["wake_at_unix_ms"] = wake_at_unix_ms
        if delay_ms is not None:
            body["delay_ms"] = delay_ms
        return self.post(f"/v1/runs/{self._id(run_id)}/reschedule", body)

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

    def get_memory(self, store: str, key: str) -> dict:
        """One key of the caller's scope's durable memory: ``{"store", "key", "value",
        "revision", "updated_at_unix_ms", "updated_by"}`` (revision 0: absent)."""
        reply = self.get(f"/v1/memory/{urllib.parse.quote(store, safe='')}/{urllib.parse.quote(key, safe='')}")
        if self.codec is not None:
            reply = {**reply, "value": self.codec.decode(reply.get("value"))}
        return reply

    def list_memory(self, store: str, prefix: Optional[str] = None, after: Optional[str] = None,
                    limit: Optional[int] = None) -> dict:
        """Keys of one store of the caller's scope's durable memory, in key order:
        ``{"entries": [...], "next"}`` (at most 100 per page)."""
        query = urllib.parse.urlencode({k: v for k, v in {"prefix": prefix, "after": after, "limit": limit}.items()
                                        if v is not None})
        reply = self.get(f"/v1/memory/{urllib.parse.quote(store, safe='')}" + (f"?{query}" if query else ""))
        if self.codec is not None:
            reply = {**reply, "entries": [{**e, "value": self.codec.decode(e.get("value"))} for e in reply["entries"]]}
        return reply

    def put_memory(self, store: str, key: str, value: Any, expected_revision: Optional[int] = None,
                   ttl_ms: Optional[int] = None) -> dict:
        """Write one key of the caller's scope's durable memory: ``{"written", "revision"}``.
        With ``expected_revision`` (0: the key must not exist) a mismatch raises stale_revision."""
        body: Dict[str, Any] = {"value": self.codec.encode(value) if self.codec is not None else value}
        if expected_revision is not None:
            body["expected_revision"] = expected_revision
        if ttl_ms is not None:
            body["ttl_ms"] = ttl_ms
        return self.post(f"/v1/memory/{urllib.parse.quote(store, safe='')}/{urllib.parse.quote(key, safe='')}", body)

    def delete_memory(self, store: str, key: str, expected_revision: Optional[int] = None) -> dict:
        """Delete one key of the caller's scope's durable memory: ``{"deleted"}``."""
        body: Dict[str, Any] = {} if expected_revision is None else {"expected_revision": expected_revision}
        return self.post(f"/v1/memory/{urllib.parse.quote(store, safe='')}/{urllib.parse.quote(key, safe='')}/delete", body)

    def deploy(self, workflows: list, operations: Optional[dict] = None, dry_run: bool = False) -> dict:
        """Deploy workflow definitions to the running server, with an operator token.

        ``operations`` sets how new operations run, by ``name@version``. Repeating a
        deployment changes nothing. A refusal is a ``LoomError`` with code
        ``deployment_refused`` whose ``body["error"]["problems"]`` lists every problem."""
        return self.post("/v1/deployments", {"workflows": workflows, "operations": operations or {},
                                             "dry_run": dry_run})

    def retire(self, workflows: list, operations: Optional[list] = None, dry_run: bool = False) -> dict:
        """Stop new runs of versions deployed with ``deploy``, given as ``(name, version)``."""
        return self.post("/v1/deployments/retire", {"workflows": [list(w) for w in workflows],
                                                    "operations": [list(o) for o in operations or []],
                                                    "dry_run": dry_run})

    def deployments(self) -> dict:
        """The deployed ``workflows``, the last ``retired``, the ``operations``, and what
        became of the server's ``folder``."""
        return self.get("/v1/deployments")

    def deployment(self, name: str, version: str) -> dict:
        """One deployed version with its ``definition``, also when it was retired."""
        return self.get(f"/v1/deployments/{self._id(name)}/{self._id(version)}")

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
               journal: str = "reuse", step_inputs: Optional[dict] = None, allow_active: bool = False) -> Any:
        """Run a finished run again from ``step_id``: that step and every step after
        it run again, the others keep their recorded results. With ``journal="reuse"``
        recorded calls whose input is unchanged are reused; ``"fresh"`` runs them all.
        ``step_inputs`` (``{step_id: input}``) corrects steps' inputs; each corrected
        step runs again too, with what depends on it. ``allow_active=True`` also forks
        a run that is still active (see ``fork``).
        Returns the new ``workflow_id`` with ``reused_steps`` and ``rerun_steps``."""
        body = {"command_id": command_id, "step_id": step_id, "journal": journal}
        if host_run_id is not None:
            body["host_run_id"] = host_run_id
        if step_inputs:
            body["step_inputs"] = [{"step_id": k, "input": v} for k, v in step_inputs.items()]
        if allow_active:
            body["allow_active"] = True
        return self.post(f"/v1/runs/{urllib.parse.quote(run_id, safe='')}/rewind", body)

    def fork(self, run_id: str, step_id: str, command_id: str, host_run_id: Optional[str] = None,
             journal: str = "reuse", step_inputs: Optional[dict] = None) -> Any:
        """Fork a run, active or finished, from ``step_id`` into a new run that reuses
        the steps before it and runs from there, for example with other
        ``step_inputs``; the original goes on unchanged. A step still running outside
        the forked part refuses the fork (``step_still_running``)."""
        body = {"command_id": command_id, "step_id": step_id, "journal": journal}
        if host_run_id is not None:
            body["host_run_id"] = host_run_id
        if step_inputs:
            body["step_inputs"] = [{"step_id": k, "input": v} for k, v in step_inputs.items()]
        return self.post(f"/v1/runs/{urllib.parse.quote(run_id, safe='')}/fork", body)

    def send_request(self, run_id: str, step_id: str, name: str, value: Any, request_id: str,
                     timeout_ms: int = 30000) -> Any:
        """Send a synchronous request to a step waiting in code; returns its response.

        Retrying the same ``request_id`` returns the same response. A step that is
        not waiting for ``name`` yet gets it queued until its next wait for ``name``.
        Raises ``LoomError`` with ``request_not_accepted`` if the step finished before
        it was delivered, ``request_queue_full`` past 32 queued, and
        ``request_timeout`` (504) if it did not answer in time.
        """
        reply = self.post(f"/v1/runs/{run_id}/requests", {"request_id": request_id, "step_id": step_id,
                                                          "name": name, "value": self._encode(value),
                                                          "timeout_ms": timeout_ms})
        return self._decode(reply.get("response"))

    def post(self, path: str, body: dict, timeout: Optional[float] = None) -> Any:
        return self.request("POST", path, body, timeout)

    def get(self, path: str) -> Any:
        return self.request("GET", path)
