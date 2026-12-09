# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Qualification-only TCP fault proxy; each proxy owns only its node's connections."""
import socket
import socketserver
import threading


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        p = self.server
        if p.mode == 'down':
            return
        try:
            upstream = socket.create_connection(p.target, timeout=2)
        except OSError:
            return
        self.request.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        upstream.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        upstream.settimeout(None)
        pair = (self.request, upstream)
        with p.lock:
            p.pairs.add(pair)
        def copy(source, dest):
            try:
                while True:
                    chunk = source.recv(65536)
                    if not chunk:
                        break
                    # Drop bytes without closing either socket: a real black hole.
                    if p.mode != 'blackhole':
                        dest.sendall(chunk)
            except OSError:
                pass
            finally:
                for s in pair:
                    try: s.shutdown(socket.SHUT_RDWR)
                    except OSError: pass
        thread = threading.Thread(target=copy, args=pair, daemon=True)
        thread.start()
        copy(upstream, self.request)
        upstream.close()
        with p.lock:
            p.pairs.discard(pair)


class FaultProxy(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True
    def __init__(self, target):
        self.target, self.mode = target, 'up'
        self.lock, self.pairs = threading.Lock(), set()
        super().__init__(('127.0.0.1', 0), Handler)
        threading.Thread(target=self.serve_forever, daemon=True).start()
    def change(self, mode):
        self.mode = mode
        if mode == 'down':
            with self.lock:
                pairs = list(self.pairs)
            for pair in pairs:
                for s in pair:
                    try: s.shutdown(socket.SHUT_RDWR)
                    except OSError: pass
    def close(self):
        self.change('down')
        self.shutdown()
        self.server_close()
