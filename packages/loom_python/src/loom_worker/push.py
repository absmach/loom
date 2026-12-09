# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Serve Loom push invocations from an HTTP function (standard library only).

Loom invokes a registered push endpoint once per remote attempt, signed with the
Standard Webhooks scheme. ``PushHandler`` verifies the request, runs the same
handlers a ``Worker`` runs, and answers with the completion. Journal calls go back
to Loom with the invocation's attempt token, which reaches only that attempt.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import logging
import time
from typing import Any, Callable, Dict, Iterable, List, Mapping, Optional, Tuple, Union

from .client import Client
from .context import Context
from .worker import Handler, Hooks, run_handler

log = logging.getLogger("loom_worker.push")

Secret = Union[str, bytes]
Response = Tuple[int, Dict[str, str], bytes]


def _secret_bytes(secret: Secret) -> bytes:
    if isinstance(secret, bytes) and secret:
        return secret
    if isinstance(secret, str) and secret.startswith("whsec_"):
        return base64.b64decode(secret[len("whsec_"):])
    if isinstance(secret, str) and secret:
        return secret.encode("utf-8")
    raise ValueError("secret must be a non-empty string or bytes")


def _reply(status: int, value: Any) -> Response:
    return status, {"content-type": "application/json"}, json.dumps(value).encode("utf-8")


class PushHandler:
    """Handles one invocation at a time; thread-safe, so a server may share it.

    ``handlers`` maps ``(operation, version)`` to handler functions, as for ``Worker``.
    ``secrets`` are the endpoint secrets configured in Loom (``whsec_`` base64 or raw;
    several while rotating). Before each new step, if less than ``reserve_ms`` is left
    before the invocation deadline (default 10 % of the invocation, at least 5 s), the
    step pauses instead of starting, and Loom invokes the function again with the
    journal so far; ``auto_yield=False`` turns that off.
    """

    def __init__(self, secrets: Union[Secret, Iterable[Secret]], handlers: Dict[Tuple[str, str], Handler],
                 tolerance_s: int = 300, auto_yield: bool = True, reserve_ms: Optional[int] = None,
                 client_factory: Callable[[str, str], Client] = lambda url, token: Client(url, token),
                 hooks: Optional[Hooks] = None, codec: Any = None):
        listed = [secrets] if isinstance(secrets, (str, bytes)) else list(secrets)
        self.keys: List[bytes] = [_secret_bytes(s) for s in listed]
        if not self.keys:
            raise ValueError("secret is required")
        if not handlers:
            raise ValueError("register at least one handler")
        self.handlers = dict(handlers)
        self.tolerance_s = tolerance_s
        self.auto_yield = auto_yield
        self.reserve_ms = reserve_ms
        self.client_factory = client_factory
        self.hooks = hooks
        self.codec = codec

    def handle(self, method: str, headers: Mapping[str, str], body: bytes) -> Response:
        """Return ``(status, headers, body)`` for one HTTP request. Header names are case-insensitive."""
        if method.upper() != "POST":
            return _reply(405, {"error": "method_not_allowed"})
        lowered = {k.lower(): v for k, v in headers.items()}
        if not self.verify(lowered.get("webhook-id"), lowered.get("webhook-timestamp"),
                           lowered.get("webhook-signature", ""), body):
            return _reply(401, {"error": "invalid_signature"})
        try:
            invocation = json.loads(body)
            envelope, identity = invocation["envelope"], invocation["identity"]
        except (ValueError, KeyError, TypeError):
            return _reply(400, {"error": "invalid_body"})
        handler = self.handlers.get((envelope.get("operation"), envelope.get("operation_version")))
        if handler is None:
            return _reply(200, {"outcome": "failed", "output": {"reason": "no_handler"},
                                "receipt_ref": "loom-python:no-handler", "retryable": False})
        ctx = Context(self.client_factory(invocation["callback_url"], invocation["token"]), identity, envelope,
                      self.codec)
        ctx.deadline_unix_ms = invocation.get("deadline_unix_ms")
        if self.auto_yield and isinstance(ctx.deadline_unix_ms, int):
            reserve = self.reserve_ms
            if reserve is None:
                reserve = max(5000, (ctx.deadline_unix_ms - time.time() * 1000) / 10)

            def before_step(_key: str, ctx: Context = ctx, reserve: float = reserve) -> None:
                if ctx.remaining_ms < reserve:
                    ctx.sleep(f"loom:continue/{ctx.attempt_id}", 1)

            ctx.before_step = before_step
        return _reply(200, run_handler(handler, ctx, hooks=self.hooks))

    def verify(self, webhook_id: Optional[str], timestamp: Optional[str], signatures: str, body: bytes) -> bool:
        if not webhook_id or not timestamp:
            return False
        try:
            ts = int(timestamp)
        except ValueError:
            return False
        if abs(time.time() - ts) > self.tolerance_s:
            return False
        message = f"{webhook_id}.{timestamp}.".encode("utf-8") + body
        offered = [s[3:] for s in signatures.split(" ") if s.startswith("v1,")]
        for key in self.keys:
            expected = base64.b64encode(hmac.new(key, message, hashlib.sha256).digest()).decode("ascii")
            if any(hmac.compare_digest(expected, sig) for sig in offered):
                return True
        return False

    def wsgi(self, environ: Dict[str, Any], start_response: Callable) -> List[bytes]:
        """A WSGI application (Flask, Django or ``wsgiref``)."""
        length = int(environ.get("CONTENT_LENGTH") or 0)
        body = environ["wsgi.input"].read(length) if length else b""
        headers = {k[5:].replace("_", "-").lower(): v for k, v in environ.items() if k.startswith("HTTP_")}
        status, response_headers, payload = self.handle(environ.get("REQUEST_METHOD", "GET"), headers, body)
        reason = {200: "OK", 400: "Bad Request", 401: "Unauthorized", 405: "Method Not Allowed"}.get(status, "")
        start_response(f"{status} {reason}", list(response_headers.items()))
        return [payload]

    async def asgi(self, scope: Dict[str, Any], receive: Callable, send: Callable) -> None:
        """An ASGI application (FastAPI, Starlette, Uvicorn). The handler runs in a thread."""
        import asyncio

        if scope.get("type") != "http":
            return
        chunks = []
        while True:
            message = await receive()
            chunks.append(message.get("body", b""))
            if not message.get("more_body"):
                break
        headers = {k.decode("latin-1").lower(): v.decode("latin-1") for k, v in scope.get("headers", [])}
        loop = asyncio.get_running_loop()
        status, response_headers, payload = await loop.run_in_executor(
            None, self.handle, scope.get("method", "GET"), headers, b"".join(chunks))
        await send({"type": "http.response.start", "status": status,
                    "headers": [(k.encode(), v.encode()) for k, v in response_headers.items()]})
        await send({"type": "http.response.body", "body": payload})

    def lambda_handler(self, event: Dict[str, Any], _context: Any = None) -> Dict[str, Any]:
        """An AWS Lambda function URL (or API Gateway HTTP API v2) handler."""
        body = event.get("body") or ""
        raw = base64.b64decode(body) if event.get("isBase64Encoded") else body.encode("utf-8")
        method = event.get("requestContext", {}).get("http", {}).get("method", "GET")
        status, headers, payload = self.handle(method, event.get("headers") or {}, raw)
        return {"statusCode": status, "headers": headers, "body": payload.decode("utf-8")}


__all__ = ["PushHandler"]
