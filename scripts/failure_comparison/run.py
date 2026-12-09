#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Run the failure comparison (docs/internal/comparison-draft.md).

    python3 scripts/failure_comparison/run.py --system loom --output /tmp/cmp
    python3 scripts/failure_comparison/run.py --system loom --scenario B --mode recommended

One agent (plan, search/0, search/1, charge, answer) runs against a provider
fixture that counts calls; the harness injects each fault:

  A  worker loss: SIGKILL the worker as `charge` arrives (plan and both
     searches have returned); a replacement worker is started at once.
  B  lost reply after a committed effect: the provider commits `charge`, then
     the worker is killed before it hears back; a replacement is started.
  C  revoked authority: the starter's access is revoked as `search/0` arrives;
     the worker stays up.

Each system runs with its documented defaults (`--mode default`) and with its
recommended idempotency practice (`--mode recommended`). Results go to
<output>/<system>-<scenario>-<mode>.json with the provider log, and a summary
table to stdout.
"""

import argparse
import json
import os
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)

from provider import Provider  # noqa: E402

CALLS = ["plan", "search/0", "search/1", "charge", "answer"]
TERMINAL = {"completed", "failed", "cancelled", "suspended"}


def die_with_parent():
    """Run in a child before exec: Linux kills it if the thread that started it
    exits (for example when a memory watchdog kills the runner), so no server is
    orphaned. Start children from the main thread only."""
    try:
        import ctypes
        ctypes.CDLL("libc.so.6", use_errno=True).prctl(1, signal.SIGKILL)  # PR_SET_PDEATHSIG
    except OSError:
        pass


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


class Loom:
    """Loom service (loom_host.exs) with Python workers (loom_agent.py)."""

    name = "loom"

    def __init__(self, provider_url, mode, logs):
        self.provider_url, self.mode, self.logs = provider_url, mode, logs
        self.port = free_port()
        self.url = f"http://127.0.0.1:{self.port}"
        self.revoke_file = os.path.join(tempfile.mkdtemp(prefix="loom-cmp-"), "revoked")
        sys.path.insert(0, os.path.join(ROOT, "packages", "loom_python", "src"))
        from loom_worker import Client
        self.app = Client(self.url, "starter")

    def start(self):
        env = {**os.environ, "MIX_ENV": os.environ.get("MIX_ENV", "test"), "PORT": str(self.port),
               "REVOKE_FILE": self.revoke_file}
        self.host = subprocess.Popen(["mix", "run", "--no-halt", os.path.join(HERE, "loom_host.exs")],
                                     cwd=os.path.join(ROOT, "packages", "loom_server"), env=env,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                                     start_new_session=True, preexec_fn=die_with_parent)
        log = open(os.path.join(self.logs, "loom-host.log"), "w")
        for line in self.host.stdout:
            log.write(line)
            if line.startswith("LOOM_READY"):
                threading.Thread(target=lambda: [log.write(x) for x in self.host.stdout], daemon=True).start()
                return
        raise SystemExit("Loom did not start; see loom-host.log")

    def stop(self):
        if self.host.poll() is None:
            os.killpg(self.host.pid, signal.SIGTERM)
            self.host.wait(timeout=15)

    def start_worker(self, name):
        env = {**os.environ, "LOOM_URL": self.url, "PROVIDER_URL": self.provider_url, "MODE": self.mode}
        log = open(os.path.join(self.logs, f"{name}.log"), "w")
        return subprocess.Popen([sys.executable, os.path.join(HERE, "loom_agent.py"), name], env=env,
                                stdout=log, stderr=subprocess.STDOUT, preexec_fn=die_with_parent)

    def submit(self, run_id):
        reply = self.app.post("/v1/runs", {"command_id": run_id, "host_run_id": run_id, "workflow": "agent",
                                           "version": "1", "input": {}})
        return reply["workflow_id"]

    def status(self, run):
        # The starter may have lost access (C); the harness reads as the operator would.
        from loom_worker import Client, LoomError
        try:
            snapshot = Client(self.url, "worker").get(f"/v1/runs/{run}")
        except LoomError:
            snapshot = self.app.get(f"/v1/runs/{run}")
        return snapshot["status"], snapshot

    def revoke(self):
        open(self.revoke_file, "w").close()

    def describe(self, snapshot):
        step = snapshot["steps"][0]
        return {"attempts": [{"number": a["number"], "status": a["status"],
                              "retry": (a.get("retry") or {}).get("reason")} for a in step.get("attempts", [])],
                "step_status": step["status"], "output": step.get("output")}


SYSTEMS = {"loom": Loom}


def run(system_cls, scenario, mode, output, timeout):
    provider = Provider()
    provider_url, server = provider.serve()
    logs = os.path.join(output, f"{system_cls.name}-{scenario}-{mode}")
    os.makedirs(logs, exist_ok=True)
    system = system_cls(provider_url, mode, logs)
    system.start()
    workers, marks = [], {}
    try:
        first = system.start_worker("worker-1")
        workers.append(first)

        def kill_first(drop=False):
            marks["fault"] = time.time()
            os.kill(first.pid, signal.SIGKILL)
            first.wait()
            # Started from the main thread below: a child started from this
            # request thread would die with it (PR_SET_PDEATHSIG is per thread).
            marks["replace"] = True
            return "drop" if drop else None

        def revoke():
            marks["fault"] = time.time()
            system.revoke()

        if scenario == "A":
            provider.before["charge"] = lambda: kill_first(drop=True)
        elif scenario == "B":
            provider.after["charge"] = kill_first
        else:
            provider.before["search/0"] = revoke

        run_id = system.submit(f"cmp-{scenario}-{mode}-{int(time.time())}")
        deadline, status, snapshot = time.time() + timeout, None, None
        while time.time() < deadline:
            if marks.pop("replace", False):
                workers.append(system.start_worker("worker-2"))
            try:
                status, snapshot = system.status(run_id)
            except (urllib.error.URLError, OSError):
                pass
            if status in TERMINAL:
                break
            time.sleep(0.25)
        fault = marks.get("fault")
        # Time from the fault to the next call that did work; in C the request
        # that triggered the revocation itself does not count.
        resumed = provider.first_work_after(fault, skip=1 if scenario == "C" else 0) if fault else None
        counts = provider.counts()
        result = {
            "system": system_cls.name, "scenario": scenario, "mode": mode,
            "final_status": status if status in TERMINAL else f"not finished after {timeout} s ({status})",
            "requests": {c: counts["requests"].get(c, 0) for c in CALLS},
            "effects": {c: counts["effects"].get(c, 0) for c in CALLS},
            "fault_at": fault,
            "resumed_after_s": round(resumed - fault, 1) if resumed and fault else None,
            "calls_after_fault": [name for t, name, _, _ in provider.log if fault and t > fault],
            "details": system.describe(snapshot) if snapshot else None,
            "provider_log": [{"t": round(t - (fault or t), 3), "call": n, "key": k, "outcome": o}
                             for t, n, k, o in provider.log],
        }
        with open(os.path.join(output, f"{system_cls.name}-{scenario}-{mode}.json"), "w") as f:
            json.dump(result, f, indent=2)
        return result
    finally:
        for w in workers:
            if w.poll() is None:
                w.terminate()
                w.wait(timeout=10)
        system.stop()
        server.shutdown()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--system", choices=sorted(SYSTEMS), required=True)
    parser.add_argument("--scenario", choices=["A", "B", "C"], action="append")
    parser.add_argument("--mode", choices=["default", "recommended"], action="append")
    parser.add_argument("--output", default=tempfile.mkdtemp(prefix="failure-comparison-"))
    parser.add_argument("--timeout", type=int, default=120)
    args = parser.parse_args()
    os.makedirs(args.output, exist_ok=True)
    rows = []
    for scenario in args.scenario or ["A", "B", "C"]:
        for mode in args.mode or ["default", "recommended"]:
            r = run(SYSTEMS[args.system], scenario, mode, args.output, args.timeout)
            rows.append(r)
            print(f"{r['system']:8} {scenario} {mode:11} {r['final_status']:10} "
                  f"effects {' '.join(f'{c}={r['effects'][c]}' for c in CALLS)}  "
                  f"resumed {r['resumed_after_s']} s  after fault {r['calls_after_fault']}", flush=True)
    print(f"\nResults: {args.output}")


if __name__ == "__main__":
    main()
