#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""make_evidence.py RUN_DIR OUT_DIR: a release check's reports as a qualification record.

Copies the reports of a passed check_postgres_release.py run to OUT_DIR (normally
docs/internal/qualification/vX.Y.Z) with the run's and the checkout's paths replaced by
<evidence> and <checkout>, refuses any report that still names a home directory, and
writes evidence-index.json with every report's and log's SHA-256.
"""
import hashlib
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]

REPORTS = {
    "release-report.json": "report.json",
    "dashboard-report.json": "dashboard/report.json",
    "dashboard-browser.json": "dashboard/dashboard-browser.json",
    "dashboard-timeline-browser.json": "dashboard/dashboard-timeline-browser.json",
    "engine-report.json": "engine/report.json",
    "effects-report.json": "effects/report.json",
    "outbox-report.json": "outbox/report.json",
    "remote-report.json": "remote/report.json",
    "code-report.json": "code/report.json",
    "embedded-report.json": "embedded/report.json",
}

PRIVATE = re.compile(r"/home/|/Users/|/root/|/tmp/claude")


def sha(data):
    return hashlib.sha256(data).hexdigest()


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    run, out = pathlib.Path(sys.argv[1]).resolve(), pathlib.Path(sys.argv[2]).resolve()
    release = json.loads((run / "report.json").read_text())
    if release.get("result") != "passed":
        sys.exit(f"{run / 'report.json'} did not pass")
    out.mkdir(parents=True, exist_ok=True)
    index = {"raw_evidence": f"{run.name} (local; not committed)", "source_sha256": release["source_sha256"],
             "reports": {}, "log_sha256": {}}
    for name, source in REPORTS.items():
        text = (run / source).read_text().replace(str(run), "<evidence>").replace(str(ROOT), "<checkout>")
        private = PRIVATE.search(text)
        if private:
            sys.exit(f"{source} still names a local path: {private.group()}")
        (out / name).write_text(text)
        index["reports"][name] = sha(text.encode())
    for log in sorted(run.rglob("*.log")):
        index["log_sha256"][str(log.relative_to(run))] = sha(log.read_bytes())
    (out / "evidence-index.json").write_text(json.dumps(index, indent=1) + "\n")
    print(len(index["reports"]), "reports,", len(index["log_sha256"]), "logs; source", index["source_sha256"][:8])


if __name__ == "__main__":
    main()
