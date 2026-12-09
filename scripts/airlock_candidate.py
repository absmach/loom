# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Source identity for the companion Airlock checkout; excludes ignored build data."""
import hashlib
import os
from pathlib import Path
import subprocess


def candidate():
    root = Path(os.environ.get("LOOM_AIRLOCK_PATH", Path(__file__).resolve().parents[2] / "airlock")).resolve()
    files = subprocess.check_output(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd=root).split(b"\0")
    digest = hashlib.sha256()
    for raw in sorted(set(files)):
        if not raw or raw.endswith(b".md"):
            continue
        path = root / os.fsdecode(raw)
        if path.is_file():
            data = path.read_bytes()
            digest.update(raw + b"\0" + str(len(data)).encode() + b"\0" + data)
    return {"path": str(root), "base_revision": subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip(),
            "source_sha256": digest.hexdigest()}
