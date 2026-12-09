#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Qualify persisted repair bounds and verified progress across disposable VMs."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / "examples/dashboard_host"


def main():
    with tempfile.TemporaryDirectory(prefix="loom-host-repair-") as directory:
        # Explicit restart recovery: the run is suspended at the abrupt exit for
        # the operator flow this qualifies (the automatic default is covered by
        # the SDK's crash recovery suite).
        env = dict(os.environ, MIX_ENV="dev", PHX_SERVER="false", LOOM_RESTART_RECOVERY="explicit",
                   LOOM_STORAGE=os.environ.get("LOOM_STORAGE", "postgres"),
                   LOOM_MNESIA_DIR=str(Path(directory) / "mnesia"))
        evidence = str(Path(directory) / "repair.term")
        for mode in ["pause", "resume", "verify"]:
            subprocess.run(["mix", "run", "--no-start", "scripts/qualify_repair.exs", mode, evidence],
                           cwd=HOST, env=env, check=True, timeout=90)
    print(json.dumps({"result": "passed", "vms": 3, "abrupt_exits": 2,
                      "checks": ["durable repair admission and usage", "source evidence reverified",
                                 "repeated candidate blocks another invocation",
                                 "original deadline retained", "receipt replay admits no work"]}))


if __name__ == "__main__":
    main()
