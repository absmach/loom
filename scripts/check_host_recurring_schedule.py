#!/usr/bin/env python3
"""Qualify recurring occurrences at both submission crash windows and full restore.

Uses four disposable local VMs and deterministic operations; no providers, live
preview data, network listener or user repositories are involved.
"""
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / "examples/dashboard_host"


def main():
    with tempfile.TemporaryDirectory(prefix="loom-recurring-") as directory:
        env = dict(os.environ, MIX_ENV="dev", PHX_SERVER="false",
                   LOOM_STORAGE=os.environ.get("LOOM_STORAGE", "mnesia"),
                   LOOM_MNESIA_DIR=str(Path(directory) / "mnesia"))
        evidence = str(Path(directory) / "evidence.term")
        for mode in ["intent", "ack", "backup", "restore"]:
            subprocess.run(["mix", "run", "--no-start", "scripts/qualify_recurring_schedule.exs", mode, evidence],
                           cwd=HOST, env=env, check=True, timeout=90)
    print(json.dumps({"result": "passed", "vms": 4, "abrupt_exits": 3,
                      "checks": ["automatic occurrence intent survives VM loss before submission",
                                 "coalesced missed slots retain their identity and cursor",
                                 "created workflow survives VM loss before occurrence acknowledgement",
                                 "revoked submit authority cannot replay already-created work",
                                 "manual trigger and administration receipt replay create no extra workflow",
                                 "pause, occurrence history and receipts survive full backup/restore",
                                 "restore returns to its recovery point and loses newer acknowledgements"]}))


if __name__ == "__main__":
    main()
