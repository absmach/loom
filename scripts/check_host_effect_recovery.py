#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Qualify durable host evidence across four VMs without providers or shared data."""
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / "examples/dashboard_host"


def main():
    with tempfile.TemporaryDirectory(prefix="loom-host-recovery-") as directory:
        # Explicit restart recovery: every run active at an abrupt exit is
        # suspended for an operator, which this qualification resumes by hand.
        # The automatic default is covered by the SDK's crash recovery suite.
        env = dict(os.environ, MIX_ENV="dev", PHX_SERVER="false", LOOM_RESTART_RECOVERY="explicit",
                   LOOM_STORAGE=os.environ.get("LOOM_STORAGE", "postgres"),
                   LOOM_MNESIA_DIR=str(Path(directory) / "mnesia"))
        evidence = str(Path(directory) / "run.json")
        for mode in ["commit", "verify", "verify_budget", "verify_resume"]:
            subprocess.run(["mix", "run", "--no-start", "scripts/qualify_effect_recovery.exs", mode, evidence],
                           cwd=HOST, env=env, check=True, timeout=90)
    print("Host effect recovery qualification passed (four VMs, three abrupt exits)")


if __name__ == "__main__":
    main()
