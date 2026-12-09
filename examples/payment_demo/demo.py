#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Payment demo: a worker is killed mid-charge, the card is charged exactly once,
and the charge is refunded when a later step fails.

    python3 examples/payment_demo/demo.py

It starts the Loom service (host.exs), a fake payment provider and Python
workers, then runs two orders:

  1. An order whose item is out of stock. The payment provider takes the money
     and the worker is killed with SIGKILL before it can report the charge.
     A second worker takes over: Loom repeats the charge with the same
     idempotency key, so the provider returns the existing charge rather than
     charging again. Shipping then fails, and Loom's saga refunds the charge.
  2. An order that ships: charged once, never refunded.

The demo checks the provider's ledger and exits non-zero if any expectation
fails. See README.md.
"""

import json
import logging
import os
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(ROOT, "packages", "loom_python", "src"))

from loom_worker import Client, Failed, LoomError, Result, TransportError, Worker  # noqa: E402

OUT_OF_STOCK = {"lamp-blue"}


# --- The worker: three operations, each a plain Python function ---------------

def call_provider(path, body, idempotency_key):
    request = urllib.request.Request(
        os.environ["PROVIDER_URL"] + path, data=json.dumps(body).encode(), method="POST",
        headers={"Content-Type": "application/json", "Idempotency-Key": idempotency_key})
    with urllib.request.urlopen(request, timeout=10) as reply:
        return json.loads(reply.read())


def charge(ctx):
    order = ctx.workflow_input
    amount = {"amount": order["amount"], "currency": order["currency"]}
    # One journaled call: Loom hands it the same idempotency key on every
    # attempt, and records its undo next to it.
    payment = ctx.step("card", "idempotent_mutation",
                       lambda key: call_provider("/charges", {**amount, "order": order["order_id"]}, key),
                       input=amount,
                       compensate={"operation": "payments.refund", "version": "1", "input": amount})
    return Result({"charge_id": payment["id"]}, receipt_ref=payment["id"])


def ship(ctx):
    order = ctx.workflow_input
    if order["sku"] in OUT_OF_STOCK:
        raise Failed({"reason": "out_of_stock", "sku": order["sku"]}, retryable=False)
    return Result({"tracking": "trk_" + order["order_id"]}, receipt_ref="trk_" + order["order_id"])


def refund(ctx):
    undo = ctx.input["step"]  # {workflow_id, step_id, call, status, input, output, run_input}
    charge_id = undo["output"]["id"]
    body = {"charge": charge_id, "amount": undo["input"]["amount"]}
    refunded = ctx.step("refund", "idempotent_mutation", lambda key: call_provider("/refunds", body, key))
    return Result({"refund_id": refunded["id"]}, receipt_ref=refunded["id"])


HANDLERS = {("payments.charge", "1"): charge, ("shipping.ship", "1"): ship,
            ("payments.refund", "1"): refund}


class OneLine(logging.Formatter):
    """Worker log lines without tracebacks: a call that fails while Loom is down is expected."""

    def format(self, record):
        return f"           [{record.name} {os.environ.get('WORKER_NAME', '')}] {record.getMessage()}"


def run_worker(name):
    os.environ["WORKER_NAME"] = name
    handler = logging.StreamHandler()
    handler.setFormatter(OneLine())
    logging.basicConfig(level=logging.WARNING, handlers=[handler])
    worker = Worker(Client(os.environ["LOOM_URL"], "worker"), HANDLERS, name=name, heartbeat_s=1.0)
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    worker.run(stop, wait_ms=1000)


# --- A fake payment provider that deduplicates by idempotency key -------------

class Provider:
    """One charge or refund per idempotency key; a repeat returns the existing one.
    ``on_first[path]`` runs once, after the first new record on that path is
    stored and before the caller hears back: the demo's crash points."""

    def __init__(self):
        self.lock = threading.Lock()
        self.requests = []  # (path, idempotency key)
        self.charges = {}   # key -> charge
        self.refunds = {}   # key -> refund
        self.on_first = {}  # path -> callable

    def handle(self, path, key, body):
        with self.lock:
            self.requests.append((path, key))
            book = self.charges if path == "/charges" else self.refunds
            if key in book:
                return book[key]
            prefix = "ch_" if path == "/charges" else "re_"
            record = {"id": prefix + uuid.uuid4().hex[:10], **body}
            book[key] = record
            crash = self.on_first.pop(path, None)
        if crash:
            crash()  # The money moved; now something dies before it is recorded.
        return record

    def serve(self):
        provider = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                payload = json.dumps(provider.handle(self.path, self.headers["Idempotency-Key"], body)).encode()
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


# --- The demo ------------------------------------------------------------------

def say(text):
    print(f"[{time.strftime('%H:%M:%S')}] {text}", flush=True)


def die_with_parent():
    """Run in a child before exec: Linux kills it if the thread that started it
    exits (for example when a memory watchdog kills the runner), so no server is
    orphaned. Start children from the main thread only."""
    try:
        import ctypes
        ctypes.CDLL("libc.so.6", use_errno=True).prctl(1, signal.SIGKILL)  # PR_SET_PDEATHSIG
    except OSError:
        pass


class Loom:
    """The Loom service process (host.exs), restartable on the same port and storage."""

    def __init__(self):
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            self.port = probe.getsockname()[1]
        self.url = f"http://127.0.0.1:{self.port}"
        self.process = None
        self.crashes = 0

    def start(self):
        env = {**os.environ, "MIX_ENV": os.environ.get("MIX_ENV", "test"), "PORT": str(self.port)}
        self.process = subprocess.Popen(["mix", "run", "--no-halt", os.path.join(HERE, "host.exs")],
                                        cwd=os.path.join(ROOT, "packages", "loom_server"), env=env,
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                                        start_new_session=True, preexec_fn=die_with_parent)
        seen = []
        for line in self.process.stdout:
            if line.startswith("LOOM_READY"):
                out = self.process.stdout
                threading.Thread(target=lambda: [None for _ in out], daemon=True).start()
                return
            seen.append(line)
        raise SystemExit("Loom did not start:\n" + "".join(seen[-40:]))

    def kill(self):
        """SIGKILL the whole service: no shutdown, no flush."""
        os.killpg(self.process.pid, signal.SIGKILL)
        self.crashes += 1

    def recover(self):
        """Restart the service if it died; returns True if it did."""
        if self.process.poll() is None:
            return False
        say("Loom is down; restarting it from its database")
        self.start()
        return True

    def stop(self):
        if self.process and self.process.poll() is None:
            os.killpg(self.process.pid, signal.SIGTERM)
            self.process.wait(timeout=10)


def start_worker(name, env):
    return subprocess.Popen([sys.executable, os.path.abspath(__file__), "worker", name], env=env,
                            preexec_fn=die_with_parent)


def await_run(app, loom, run_id, statuses, timeout=90):
    """Wait for a run to reach one of ``statuses``, restarting Loom if it crashed.
    None while the run does not exist yet."""
    deadline, status, run = time.time() + timeout, None, None
    while time.time() < deadline:
        loom.recover()
        try:
            run = app.get(f"/v1/runs/{run_id}")
            status = run["status"]
            if status == "suspended" and "suspended" not in statuses:
                break
            if status in statuses:
                return run
        except LoomError as err:
            if err.status != 404:
                raise
        except TransportError:
            pass  # Loom is down or restarting.
        time.sleep(0.2)
    steps = [(s["id"], s["status"], [(a["number"], a["status"], a.get("retry")) for a in s.get("attempts", [])])
             for s in (run or {}).get("steps", [])]
    raise SystemExit(f"run {run_id} stayed {status}: {steps}; suspension {(run or {}).get('suspension')}")


def submit(app, order):
    reply = app.post("/v1/runs", {"command_id": order["order_id"], "host_run_id": order["order_id"],
                                  "workflow": "checkout", "version": "1", "input": order})
    return reply["workflow_id"]


def main():
    crash_loom = "--crash-loom" in sys.argv[1:]
    durable = bool(os.environ.get("LOOM_PG_DATABASE"))
    if crash_loom and not durable:
        raise SystemExit("--crash-loom needs PostgreSQL (set LOOM_PG_DATABASE): "
                         "in-memory storage does not survive a crash")
    provider = Provider()
    provider_url, provider_server = provider.serve()
    loom = Loom()
    loom.start()
    env = {**os.environ, "LOOM_URL": loom.url, "PROVIDER_URL": provider_url}
    app = Client(loom.url, "app")
    say(f"Loom is up ({'PostgreSQL' if durable else 'memory'} storage); "
        "the payment provider deduplicates by idempotency key")
    workers = []
    failures = []

    def expect(condition, text):
        say(("ok    " if condition else "FAIL  ") + text)
        if not condition:
            failures.append(text)

    try:
        suffix = uuid.uuid4().hex[:6]
        doomed = start_worker("worker-a", env)

        def after_charge():
            os.kill(doomed.pid, signal.SIGKILL)
            if crash_loom:
                loom.kill()

        provider.on_first["/charges"] = after_charge
        if crash_loom:
            provider.on_first["/refunds"] = loom.kill

        lamp = {"order_id": f"order-1-{suffix}", "sku": "lamp-blue", "amount": 4900, "currency": "eur"}
        run = submit(app, lamp)
        say(f"Order 1 ({lamp['sku']}, 49.00 EUR) submitted; worker-a picks it up")
        doomed.wait(timeout=60)
        say(f"worker-a was killed with SIGKILL right after the provider charged the card "
            f"(exit {doomed.returncode})" + (", and so was Loom" if crash_loom else ""))
        if crash_loom:
            loom.process.wait(timeout=10)
            loom.recover()

        workers.append(start_worker("worker-b", env))
        say(f"worker-b starts; Loom gives the charge to it once worker-a's "
            f"{int(os.environ.get('LEASE_MS', '3000')) // 1000} s lease lapses")
        failed = await_run(app, loom, run, {"failed", "completed", "cancelled"})
        say(f"Order 1 ended {failed['status']}: shipping reported out of stock")

        compensation = failed.get("compensation")
        expect(isinstance(compensation, dict), "Loom started a compensation run for order 1")
        if isinstance(compensation, dict):
            if crash_loom:
                say("When the provider makes the refund, Loom is killed before it records it")
            undo = await_run(app, loom, compensation["workflow_id"], {"completed", "failed"})
            say(f"Compensation run {undo['status']}: steps {[s['id'] for s in undo['steps']]}")

        failed = await_run(app, loom, run, {"failed"})
        charge_step = next(s for s in failed["steps"] if s["id"] == "charge")
        attempts = sorted(charge_step["attempts"], key=lambda a: a["number"])
        reasons = [(a.get("retry") or {}).get("reason") for a in attempts]
        say(f"Charge step attempts: {[(a['number'], a['status']) for a in attempts]}, retry reasons {reasons}")

        mug = {"order_id": f"order-2-{suffix}", "sku": "mug-white", "amount": 1500, "currency": "eur"}
        shipped = await_run(app, loom, submit(app, mug), {"failed", "completed", "cancelled"})
        say(f"Order 2 ({mug['sku']}, 15.00 EUR) ended {shipped['status']}")

        # What the payment provider saw.
        with provider.lock:
            requests, charges, refunds = list(provider.requests), dict(provider.charges), dict(provider.refunds)
        lamp_keys = [k for p, k in requests if p == "/charges" and charges[k]["order"] == lamp["order_id"]]
        refund_keys = [k for p, k in requests if p == "/refunds"]
        lamp_charges = [c for c in charges.values() if c["order"] == lamp["order_id"]]
        mug_charges = [c for c in charges.values() if c["order"] == mug["order_id"]]
        print()
        say("Provider ledger:")
        for c in charges.values():
            print(f"           charge {c['id']}  {c['amount'] / 100:.2f} {c['currency'].upper()}  {c['order']}")
        for r in refunds.values():
            print(f"           refund {r['id']}  {r['amount'] / 100:.2f}      of {r['charge']}")
        print()
        expect("worker_lost" in reasons, "the killed worker's charge attempt was recovered as worker_lost")
        expect(len(lamp_keys) == 2 and len(set(lamp_keys)) == 1,
               f"order 1: the charge was requested {len(lamp_keys)} times, with one idempotency key")
        expect(len(lamp_charges) == 1, f"order 1: the card was charged {len(lamp_charges)} time(s)")
        refunded = [r for r in refunds.values() if lamp_charges and r["charge"] == lamp_charges[0]["id"]]
        expect(failed["status"] == "failed" and len(refunded) == 1 and len(refunds) == 1,
               f"order 1: the charge was refunded {len(refunded)} time(s) after shipping failed")
        if crash_loom:
            expect(loom.crashes == 2, f"Loom itself was killed {loom.crashes} times mid-order and restarted")
            expect(len(refund_keys) == 2 and len(set(refund_keys)) == 1,
                   f"order 1: the refund was requested {len(refund_keys)} times, with one idempotency key")
        expect(shipped["status"] == "completed" and len(mug_charges) == 1 and
               not any(r["charge"] == mug_charges[0]["id"] for r in refunds.values()),
               "order 2: shipped, charged once, never refunded")
    finally:
        for w in workers:
            w.terminate()
        for w in workers:
            w.wait(timeout=10)
        loom.stop()
        provider_server.shutdown()

    print()
    say("All expectations held." if not failures else f"{len(failures)} expectation(s) failed.")
    return 1 if failures else 0


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "worker":
        run_worker(sys.argv[2])
    else:
        sys.exit(main())
