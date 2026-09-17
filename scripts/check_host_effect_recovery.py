#!/usr/bin/env python3
"""Qualify durable host evidence across two VMs without providers or shared data."""
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / "examples/dashboard_host"


def main():
    with tempfile.TemporaryDirectory(prefix="loom-host-recovery-") as directory:
        env = dict(os.environ, MIX_ENV="dev", PHX_SERVER="false",
                   LOOM_MNESIA_DIR=str(Path(directory) / "mnesia"))
        evidence = str(Path(directory) / "run.json")
        for mode in ["commit", "verify"]:
            subprocess.run(["mix", "run", "--no-start", "scripts/qualify_effect_recovery.exs", mode, evidence],
                           cwd=HOST, env=env, check=True, timeout=90)
    print("Host effect recovery qualification passed (two VMs, abrupt exit)")


if __name__ == "__main__":
    main()
