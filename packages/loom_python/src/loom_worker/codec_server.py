# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""A codec endpoint for the Loom dashboard.

The browser sends it the encrypted values on the page and shows what it returns,
so keys and plaintext never reach Loom (the same split as a Temporal codec server).
"""
from __future__ import annotations

import base64
import json
from typing import Any, Callable, Dict, Iterable, List, Optional, Tuple, Union

MAX_BODY_BYTES = 1048576

Reply = Tuple[int, Dict[str, str], bytes]


class CodecServer:
    """``POST <path>/decode`` with ``{"values": [...]}`` answers ``{"values": [...]}``
    decoded, in order; plaintext passes through.

    ``allow_origin`` is the dashboard's origin (or a list): browsers from any other
    origin are refused, and credentials (cookies) are allowed so the endpoint can sit
    behind your own sign-in. ``authorize(method, headers)`` may refuse a request, for
    example by checking your session; without it, anyone who can reach the endpoint
    can decrypt what they send it. Serve it with ``wsgi``, ``asgi`` or
    ``lambda_handler``."""

    def __init__(self, codec: Any, allow_origin: Union[str, Iterable[str]],
                 authorize: Optional[Callable[[str, Dict[str, str]], bool]] = None, max_values: int = 64):
        if codec is None or not hasattr(codec, "decode"):
            raise TypeError("CodecServer needs a codec")
        self.origins = [allow_origin] if isinstance(allow_origin, str) else list(allow_origin)
        if not self.origins:
            raise TypeError("CodecServer needs allow_origin: the dashboard's origin")
        self.codec, self.authorize, self.max_values = codec, authorize, max_values

    def handle(self, method: str, path: str, headers: Dict[str, str], body: bytes) -> Reply:
        headers = {k.lower(): v for k, v in headers.items()}
        origin = headers.get("origin")
        allowed = origin is not None and origin in self.origins
        cors = ({"access-control-allow-origin": origin, "access-control-allow-credentials": "true", "vary": "origin"}
                if allowed else {"vary": "origin"})

        def reply(status: int, value: Any) -> Reply:
            return status, {**cors, "content-type": "application/json", "cache-control": "no-store"}, \
                json.dumps(value, ensure_ascii=False).encode("utf-8")

        if method == "OPTIONS":
            if not allowed:
                return reply(403, {"error": "origin_not_allowed"})
            return 204, {**cors, "access-control-allow-methods": "POST",
                         "access-control-allow-headers": "content-type", "access-control-max-age": "600"}, b""
        if not path.split("?")[0].endswith("/decode"):
            return reply(404, {"error": "not_found"})
        if method != "POST":
            return reply(405, {"error": "method_not_allowed"})
        # A browser on another origin is refused; a request without Origin is not a browser's.
        if origin is not None and not allowed:
            return reply(403, {"error": "origin_not_allowed"})
        if self.authorize is not None and not self.authorize(method, headers):
            return reply(401, {"error": "unauthorized"})
        if len(body) > MAX_BODY_BYTES:
            return reply(413, {"error": "request_too_large"})
        try:
            values = json.loads(body).get("values")
        except (ValueError, AttributeError):
            return reply(400, {"error": "invalid_json"})
        if not isinstance(values, list) or not 1 <= len(values) <= self.max_values:
            return reply(400, {"error": "invalid_values"})
        try:
            return reply(200, {"values": [self.codec.decode(v) for v in values]})
        except Exception:  # unknown key ID or tampered ciphertext; say which kind, not why
            return reply(422, {"error": "decode_failed"})

    def wsgi(self, environ: Dict[str, Any], start_response: Callable) -> List[bytes]:
        """A WSGI application (Flask, Django or ``wsgiref``)."""
        length = int(environ.get("CONTENT_LENGTH") or 0)
        body = environ["wsgi.input"].read(min(length, MAX_BODY_BYTES + 1)) if length else b""
        headers = {k[5:].replace("_", "-").lower(): v for k, v in environ.items() if k.startswith("HTTP_")}
        status, response_headers, payload = self.handle(environ.get("REQUEST_METHOD", "GET"),
                                                        environ.get("PATH_INFO", "/"), headers, body)
        start_response(f"{status} {_REASONS.get(status, '')}", list(response_headers.items()))
        return [payload]

    async def asgi(self, scope: Dict[str, Any], receive: Callable, send: Callable) -> None:
        """An ASGI application (FastAPI, Starlette, Uvicorn)."""
        if scope.get("type") != "http":
            return
        chunks = []
        while True:
            message = await receive()
            chunks.append(message.get("body", b""))
            if not message.get("more_body"):
                break
        headers = {k.decode("latin-1").lower(): v.decode("latin-1") for k, v in scope.get("headers", [])}
        status, response_headers, payload = self.handle(scope.get("method", "GET"), scope.get("path", "/"),
                                                        headers, b"".join(chunks))
        await send({"type": "http.response.start", "status": status,
                    "headers": [(k.encode(), v.encode()) for k, v in response_headers.items()]})
        await send({"type": "http.response.body", "body": payload})

    def lambda_handler(self, event: Dict[str, Any], _context: Any = None) -> Dict[str, Any]:
        """An AWS Lambda function URL (or API Gateway HTTP API v2) handler."""
        body = event.get("body") or ""
        raw = base64.b64decode(body) if event.get("isBase64Encoded") else body.encode("utf-8")
        method = event.get("requestContext", {}).get("http", {}).get("method", "GET")
        status, headers, payload = self.handle(method, event.get("rawPath", "/"), event.get("headers") or {}, raw)
        return {"statusCode": status, "headers": headers, "body": payload.decode("utf-8")}


_REASONS = {200: "OK", 204: "No Content", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
            404: "Not Found", 405: "Method Not Allowed", 413: "Payload Too Large", 422: "Unprocessable Entity"}

__all__ = ["CodecServer"]
