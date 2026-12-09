# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""The provider fixture shared by every system in the failure comparison.

Agents call ``POST /call/<name>`` (``plan``, ``search/0``, ``search/1``, ``charge``,
``answer``). The fixture counts every request and every *effect* (a request that
did work). With an ``Idempotency-Key`` header, a repeated key returns the first
result and does no work, as a payment provider does.

Faults are armed by the harness, not by any SDK:

* ``before`` hooks run when a call arrives, before it does any work (scenario A
  kills the worker as ``charge`` arrives, after ``plan`` and both searches
  returned; scenario C revokes the starter's access as ``search/0`` arrives).
  A hook returning ``"drop"`` drops the request: no work, no reply.
* ``after`` hooks run once the effect is committed, before the caller hears back
  (scenario B: the charge succeeds, then the worker dies).
"""

import json
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Provider:
    def __init__(self):
        self.lock = threading.Lock()
        self.log = []        # every request: (time, name, key, outcome)
        self.effects = {}    # name -> effects performed
        self.by_key = {}     # idempotency key -> result
        self.before = {}     # name -> hook, run once
        self.after = {}      # name -> hook, run once

    def call(self, name, key):
        hook = None
        with self.lock:
            hook = self.before.pop(name, None)
        if hook and hook() == "drop":
            # The caller is gone: the request does no work and gets no reply.
            with self.lock:
                self.log.append((time.time(), name, key, "dropped"))
            return None
        with self.lock:
            if key and key in self.by_key:
                self.log.append((time.time(), name, key, "deduplicated"))
                return self.by_key[key]
            result = {"name": name, "id": uuid.uuid4().hex[:8]}
            self.effects[name] = self.effects.get(name, 0) + 1
            if key:
                self.by_key[key] = result
            self.log.append((time.time(), name, key, "effect"))
            hook = self.after.pop(name, None)
        if hook:
            hook()
        return result

    def counts(self):
        with self.lock:
            requests = {}
            for _, name, _, _ in self.log:
                requests[name] = requests.get(name, 0) + 1
            return {"requests": requests, "effects": dict(self.effects)}

    def first_work_after(self, moment, skip=0):
        """When the first request after ``moment`` did work or was answered (dropped
        requests excluded), skipping the first ``skip`` such requests."""
        with self.lock:
            times = sorted(t for t, _, _, o in self.log if t > moment and o != "dropped")
        return times[skip] if len(times) > skip else None

    def serve(self):
        provider = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length") or 0)
                if length:
                    self.rfile.read(length)
                name = self.path.removeprefix("/call/")
                result = provider.call(name, self.headers.get("Idempotency-Key"))
                if result is None:
                    self.close_connection = True
                    return
                payload = json.dumps(result).encode()
                try:
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                except (BrokenPipeError, ConnectionResetError):
                    pass

            def log_message(self, *_):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        return f"http://127.0.0.1:{server.server_address[1]}", server


def call(base_url, name, key=None, timeout=30):
    """What every agent uses to reach the provider."""
    import urllib.request

    headers = {"Content-Type": "application/json"}
    if key:
        headers["Idempotency-Key"] = key
    request = urllib.request.Request(f"{base_url}/call/{name}", data=b"{}", method="POST", headers=headers)
    with urllib.request.urlopen(request, timeout=timeout) as reply:
        return json.loads(reply.read())
