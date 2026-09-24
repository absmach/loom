#!/usr/bin/env python3
"""Qualify a quiescent full Mnesia backup in fresh, disposable host databases."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / "examples/dashboard_host"


def main():
    with tempfile.TemporaryDirectory(prefix="loom-host-restore-") as directory:
        root = Path(directory)
        (root / ".restore-fixture").write_text("disposable restore qualification\n")
        for mode, database in [("backup", "source"), ("restore", "restored"),
                               ("reopen", "restored"), ("corrupt", "corrupt"),
                               ("partial", "partial")]:
            env = dict(os.environ, MIX_ENV="dev", PHX_SERVER="false",
                       LOOM_STORAGE=os.environ.get("LOOM_STORAGE", "mnesia"),
                       LOOM_MNESIA_DIR=str(root / database),
                       LOOM_RESTORE_FIXTURE_ROOT=str(root))
            subprocess.run(["mix", "run", "--no-start", "scripts/qualify_restore.exs", mode],
                           cwd=HOST, env=env, check=True, timeout=90)
        print(json.dumps({"result": "passed", "vms": 5,
                          "restore": "fresh directory from quiescent full backup",
                          "checks": ["exact tables and counters", "two isolated instances",
                                     "retained measurement report and workflow token total survive restore and abrupt reopen",
                                     "command replay and current authority", "original deadlines",
                                     "completed outputs and approval", "uncertain reservations",
                                     "host receipts and cancellation fence", "explicit continuation",
                                     "reopen after abrupt exit", "corrupt backup rejected",
                                     "missing host receipt inventory rejected before startup"]}))


if __name__ == "__main__":
    main()
