# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""The worker of check_durable_server.py. It writes every call it makes to a log, so the
check can tell a call that ran again from a result that was reused."""
import os
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "packages/loom_python/src"))

from loom_worker import Client, Failed, Worker  # noqa: E402

LOG, GATES = Path(os.environ["CALL_LOG"]), Path(os.environ["GATES"])


def log(event, ctx, key):
    line = f"{time.time():.3f} {event} {ctx.envelope['workflow_id']} {key}\n"
    descriptor = os.open(LOG, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    os.write(descriptor, line.encode())
    os.close(descriptor)


def call(ctx, key, fn=lambda: None, **options):
    def run():
        log("call", ctx, key)
        fn()
        return {"made_by": os.getpid()}
    result = ctx.step(key, "billable", run, **options)
    log("recorded", ctx, key)
    return result


def research(ctx):
    asked = ctx.envelope["input"]["workflow"]

    def hold():
        # Runs until the check opens this run's gate.
        while asked.get("gate") and not (GATES / asked["gate"]).exists():
            time.sleep(0.05)
        time.sleep(asked.get("call_s", 0))

    def limited():
        if asked.get("retry_after_ms") and not (GATES / f"{asked['name']}.limited").exists():
            (GATES / f"{asked['name']}.limited").touch()
            raise Failed({"reason": "rate_limited"}, retry_after_ms=asked["retry_after_ms"])

    ctx.rate_limit("quota", "model")
    call(ctx, "plan", circuit_breaker="provider")
    call(ctx, "limited", limited, retry={"max_attempts": 2, "initial_delay_ms": 10}, wait_ms=100)
    call(ctx, "hold", hold)
    call(ctx, "summarize", lambda: time.sleep(asked.get("call_s", 0)))
    return {"name": asked["name"]}


def report(ctx):
    call(ctx, "write")
    return {"done": True}


if __name__ == "__main__":
    token = Path(os.environ["LOOM_WORKER_TOKEN_FILE"])
    client = Client(os.environ["LOOM_URL"], lambda: token.read_text().split()[0])
    # agent.extra is the same work under a name that only a deployed workflow uses.
    handlers = {("agent.research", "1"): research, ("agent.extra", "1"): research, ("agent.report", "1"): report}
    threads = [threading.Thread(target=Worker(client, handlers, name=f"check-{os.getpid()}-{n}", heartbeat_s=1).run,
                                args=(threading.Event(),)) for n in range(4)]
    for thread in threads:
        thread.start()
