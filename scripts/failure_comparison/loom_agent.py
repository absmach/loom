# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""The comparison agent as a Loom Python worker: one journaled step that calls
plan (a model call), two searches, charge and answer (a model call).

MODE=default declares the charge as Loom's agent adapters declare a tool,
``uncertain_mutation``, and sends no idempotency key. MODE=recommended declares
it ``idempotent_mutation`` and passes Loom's stable per-call key to the provider.
"""

import os
import signal
import sys
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "..", "packages", "loom_python", "src"))

from loom_worker import Client, EffectUncertain, Result, Worker  # noqa: E402
from provider import call  # noqa: E402

PROVIDER = os.environ.get("PROVIDER_URL", "")
MODE = os.environ.get("MODE", "default")


def agent(ctx):
    plan = ctx.step("plan", "billable", lambda: call(PROVIDER, "plan"))
    found = [ctx.step(f"search/{i}", "read_only", lambda i=i: call(PROVIDER, f"search/{i}")) for i in (0, 1)]
    try:
        if MODE == "recommended":
            charge = ctx.step("charge", "idempotent_mutation", lambda key: call(PROVIDER, "charge", key))
        else:
            charge = ctx.step("charge", "uncertain_mutation", lambda: call(PROVIDER, "charge"))
    except EffectUncertain:
        # What an agent adapter tells the model: the charge may already have
        # happened. The agent answers without repeating it.
        charge = {"uncertain": True}
    answer = ctx.step("answer", "billable", lambda: call(PROVIDER, "answer"))
    return Result({"plan": plan["id"], "searches": len(found), "charge": charge, "answer": answer["id"]},
                  receipt_ref=answer["id"])


if __name__ == "__main__":
    worker = Worker(Client(os.environ["LOOM_URL"], "worker"), {("agent.run", "1"): agent},
                    name=sys.argv[1] if len(sys.argv) > 1 else "worker")
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    worker.run(stop, wait_ms=1000)
