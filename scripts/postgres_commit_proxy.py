"""Disposable PG-2 fault injector: drop a reply only AFTER observing COMMIT.
Local plaintext PostgreSQL fixture only; no logging of protocol payloads/secrets.
"""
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
        upstream = socket.create_connection(('127.0.0.1', self.server.target))
        state = {'armed': False, 'sql': b'', 'drop': False, 'committed': False}

        def close():
            for sock in (client, upstream):
                try:
                    sock.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

        def responses():
            try:
                while True:
                    tag = exact(upstream, 1)
                    size = exact(upstream, 4)
                    body = exact(upstream, struct.unpack('!I', size)[0]-4)
                    if state['drop']:
                        if tag == b'C' and body == b'COMMIT\0':
                            state['committed'] = True
                        if tag == b'Z':
                            if state['committed']:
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
                if tag == b'E' and state['armed'] and state['sql'].strip().upper() == b'COMMIT':
                    state['drop'] = True
                upstream.sendall(tag+size+body)
        except (OSError, EOFError):
            pass
        finally:
            close()
            upstream.close()


class CommitProxy(socketserver.ThreadingTCPServer):
    daemon_threads = True

    def __init__(self, target):
        self.target = target
        self.lost_commit_replies = 0
        self.counter_lock = threading.Lock()
        super().__init__(('127.0.0.1', 0), Handler)
        threading.Thread(target=self.serve_forever, daemon=True).start()
