# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Handlers shared by the integration tests and the crashing worker process."""

import os
import time

from loom_worker import Failed

CRASH_EXIT = 3


def provider(ctx, name):
    """A fake paid call: append it to the run's log so tests can count real calls."""
    with open(ctx.workflow_input["log"], "a") as log:
        log.write(f"{name} {ctx.generation}\n")
    return {"called": name}


def research(ctx):
    mode = ctx.workflow_input["mode"]
    if mode == "sleep":
        ctx.step("before", "read_only", lambda: provider(ctx, "before"))
        ctx.sleep("nap", 200)
        ctx.step("after", "read_only", lambda: provider(ctx, "after"))
        return {"slept": True}
    if mode == "wait":
        ok, value = ctx.wait("approval", "approved", 60_000)
        return {"signalled": ok, "value": value}
    if mode == "map":
        # Concurrent journaled calls, a sleep (a new attempt replays them), then children.
        def look(item):
            provider(ctx, f"look/{item}")
            return item * 10
        first = ctx.map("look", [1, 2, 3, 4], look, concurrency=2)
        ctx.sleep("between", 50)
        again = ctx.map("look", [1, 2, 3, 4], look, concurrency=2)
        kids = ctx.fan_out("kids", "leaf", [{"n": 1}, {"n": 2}])
        return {"first": first, "again": again, "kids": [k["output"] for k in kids]}
    if mode == "big":
        # Far over Loom's 64 KiB value and 128 KiB request limits: offloaded.
        doc = ctx.workflow_input["doc"]
        shouted = ctx.step("shout", "read_only", lambda: doc.upper(), input={"doc": doc})
        return {"length": len(shouted), "doc": shouted}
    if mode == "replay":
        # Inputs with floats, Unicode and nested objects, digested as Loom does.
        hits = ctx.step("search", "read_only", lambda: provider(ctx, "search"),
                        input={"q": "café ☕", "limit": 2.5, "filters": {"z": [1, None, True], "a": {}}})
        charge = ctx.step("charge", "idempotent_mutation", lambda: provider(ctx, "charge"), input={"amount": 5})
        return {"hits": hits, "charge": charge}
    if mode == "retry":
        def flaky(name, fails):
            def call():
                provider(ctx, name)
                with open(ctx.workflow_input["log"]) as log:
                    if sum(line.startswith(name + " ") for line in log) <= fails:
                        raise ConnectionError(f"{name} down")
                return name
            return call
        # Short backoffs wait in the worker; a long one pauses the step.
        quick = ctx.step("quick", "read_only", flaky("quick", 2),
                         retry={"max_attempts": 3, "initial_delay_ms": 20})
        slow = ctx.step("slow", "read_only", flaky("slow", 1),
                        retry={"max_attempts": 2, "initial_delay_ms": 1200}, wait_ms=0)
        return {"quick": quick, "slow": slow}
    if mode == "question":
        ok, answer = ctx.ask("refund", {"amount": 120}, answer_schema={"type": "object", "required": ["approved"]})
        return {"answered": ok, "answer": answer}
    if mode == "spawn":
        for n in (1, 2):
            ctx.spawn(f"leaf/{n}", "leaf", {"n": n})
        results = ctx.join("all", ["leaf/1", "leaf/2"])
        return {k: v["output"] for k, v in sorted(results.items())}
    if mode == "ask":
        ok, question = ctx.wait("q1", "question", 60_000)
        ctx.respond("q1", {"answer": question["q"].upper()})
        return {"asked": question["q"]}
    if mode == "stream":
        for token in ("Hel", "lo", "!"):
            ctx.emit("tokens", {"text": token})
        return {"text": "Hello!"}
    if mode == "final":
        raise Failed({"reason": "invalid request"}, retryable=False)
    if mode == "progress":
        # Busy in-process (no pause), answering queries until told to stop.
        state = {"polls": 0}
        ctx.on_query("progress", lambda args: {"polls": state["polls"], "echo": args})
        for n in range(150):
            state["polls"] = n
            if ctx.receive(f"stop-{n}", 0) is not None:
                return {"stopped_after": n}
            time.sleep(0.2)
        return {"stopped_after": None}
    if mode == "chat":
        first, second = ctx.receive("m1", 60_000), ctx.receive("m2", 60_000)
        return {"heard": [first["value"], second["value"]]}

    plan = ctx.step("plan", "billable", lambda: provider(ctx, "plan"), input={"q": "loom"})
    ctx.step("search/0", "read_only", lambda: provider(ctx, "search/0"))
    ctx.step("search/1", "read_only", lambda: provider(ctx, "search/1"))
    if ctx.generation == 1 and mode == "kill":
        os._exit(CRASH_EXIT)  # the process dies; Loom only sees the lease lapse
    if ctx.generation == 1 and mode == "raise":
        raise RuntimeError("worker lost between calls")
    answer = ctx.step("answer", "billable", lambda: provider(ctx, "answer"))
    return {"plan": plan, "answer": answer}


def leaf(ctx):
    return {"echo": ctx.workflow_input["n"]}


HANDLERS = {("agent.research", "1"): research, ("leaf.echo", "1"): leaf}
