#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Qualify explicitly scheduled retries and host fences across disposable VMs."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / "examples/dashboard_host"


def main():
    with tempfile.TemporaryDirectory(prefix="loom-host-schedule-") as directory:
        # Explicit restart recovery: the run is suspended at the abrupt exit for
        # the operator flow this qualifies (the automatic default is covered by
        # the SDK's crash recovery suite).
        env = dict(os.environ, MIX_ENV="dev", PHX_SERVER="false", LOOM_RESTART_RECOVERY="explicit",
                   LOOM_STORAGE=os.environ.get("LOOM_STORAGE", "postgres"),
                   LOOM_MNESIA_DIR=str(Path(directory) / "mnesia"))
        evidence = str(Path(directory) / "retry.term")
        for mode in ["inspect", "retry", "verify"]:
            subprocess.run(["mix", "run", "--no-start", "scripts/qualify_scheduled_retry.exs", mode, evidence],
                           cwd=HOST, env=env, check=True, timeout=90)
    print(json.dumps({"result": "passed", "vms": 3, "abrupt_exits": 2,
                      "checks": ["durable retry-safe evidence", "host fence blocks late original commit",
                                 "separate attempts and verified charges", "pending schedule survives restart and fires once when due",
                                 "consumed schedule replay admits nothing", "restart preserves limits and deadline"]}))


if __name__ == "__main__":
    main()
