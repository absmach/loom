# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Disposable PG-2 fault injector: drop a reply only AFTER observing COMMIT.
Local plaintext PostgreSQL fixture only; no logging of protocol payloads/secrets.
"""
import base64
import socket
import socketserver
import struct
import threading


def exact(sock, count):
    data = b''
    while len(data) < count:
        part = sock.recv(count-len(data))
        if not part:
            raise EOFError()
        data += part
    return data


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        client = self.request
        try:
            upstream = socket.create_connection(('127.0.0.1', self.server.target))
        except OSError:
            return
        # Each PostgreSQL message is small; delayed ACK/Nagle interaction would
        # add artificial latency to every parse/bind/execute through this proxy.
        client.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        upstream.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        state = {'armed': False, 'sql': b'', 'drop': False, 'committed': False,
                 'hold': False}

        def close():
            for sock in (client, upstream):
                try:
                    sock.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

        if not self.server.register(client, upstream):
            close()
            upstream.close()
            return

        def responses():
            try:
                while True:
                    tag = exact(upstream, 1)
                    size = exact(upstream, 4)
                    body = exact(upstream, struct.unpack('!I', size)[0]-4)
                    if state['drop'] or state['hold']:
                        if tag == b'C' and body == b'COMMIT\0':
                            state['committed'] = True
                        if tag == b'Z':
                            if state['committed']:
                                if state['hold']:
                                    self.server.hold_reply()
                                else:
                                    with self.server.counter_lock:
                                        self.server.lost_commit_replies += 1
                            return
                    else:
                        client.sendall(tag+size+body)
            except (OSError, EOFError):
                pass
            finally:
                close()

        try:
            size = exact(client, 4)
            upstream.sendall(size+exact(client, struct.unpack('!I', size)[0]-4))
            reader = threading.Thread(target=responses, daemon=True)
            reader.start()
            while True:
                tag = exact(client, 1)
                size = exact(client, 4)
                body = exact(client, struct.unpack('!I', size)[0]-4)
                if tag == b'P':
                    state['sql'] = body.split(b'\0', 2)[1]
                    if b'loom_pg2_drop_commit_reply' in state['sql']:
                        state['armed'] = True
                if tag == b'B' and self.server.claim_hold(body):
                    state['armed'] = True
                    state['hold_armed'] = True
                if tag == b'E' and state['armed'] and state['sql'].strip().upper() == b'COMMIT':
                    state['hold'] = state.get('hold_armed', False)
                    state['drop'] = not state['hold']
                upstream.sendall(tag+size+body)
        except (OSError, EOFError):
            pass
        finally:
            close()
            upstream.close()
            self.server.unregister(client, upstream)


class CommitProxy(socketserver.ThreadingTCPServer):
    daemon_threads = True

    def __init__(self, target):
        self.target = target
        self.lost_commit_replies = 0
        self.counter_lock = threading.Lock()
        super().__init__(('127.0.0.1', 0), Handler)
        threading.Thread(target=self.serve_forever, daemon=True).start()

    def register(self, client, upstream):
        return True

    def unregister(self, client, upstream):
        pass

    def claim_hold(self, body):
        return False


class ControlHandler(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(5)
        command = self.rfile.readline(64).strip()
        proxy = self.server.proxy
        with proxy.counter_lock:
            if command == b'arm':
                proxy.armed = True
                proxy.release_reply.clear()
            elif command == b'release':
                proxy.release_reply.set()
            elif command == b'down':
                proxy.available = False
                for sock in list(proxy.connections):
                    try:
                        sock.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass
            elif command == b'up':
                proxy.available = True
            elif command != b'status':
                self.wfile.write(b'error\n')
                return
            self.wfile.write(str(proxy.held_commit_replies).encode() + b'\n')


class EngineProxy(CommitProxy):
    """Loopback-only disposable fault controls; never used for a real database.

    Arm a single transaction containing the synthetic command ID; suppress its
    COMMIT reply, count only a confirmed COMMIT, and wait for release. Down closes
    all engine connections and refuses subsequent connections until explicit up.
    """
    marker = base64.b64encode(b'loom_pg3_hold_commit_reply')

    def __init__(self, target):
        self.armed = False
        self.available = True
        self.connections = set()
        self.held_commit_replies = 0
        self.release_reply = threading.Event()
        super().__init__(target)
        self.control = socketserver.ThreadingTCPServer(('127.0.0.1', 0), ControlHandler)
        self.control.daemon_threads = True
        self.control.proxy = self
        threading.Thread(target=self.control.serve_forever, daemon=True).start()

    def register(self, client, upstream):
        with self.counter_lock:
            if not self.available:
                return False
            self.connections.update((client, upstream))
            return True

    def unregister(self, client, upstream):
        with self.counter_lock:
            self.connections.difference_update((client, upstream))

    def claim_hold(self, body):
        with self.counter_lock:
            if self.armed and self.marker in body:
                self.armed = False
                return True
            return False

    def hold_reply(self):
        with self.counter_lock:
            self.held_commit_replies += 1
        # Bounded even if the test crashes. No acknowledgement is forwarded.
        self.release_reply.wait(30)

    def shutdown(self):
        self.release_reply.set()
        self.control.shutdown()
        self.control.server_close()
        super().shutdown()
