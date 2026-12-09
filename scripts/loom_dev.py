#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Run Loom's development CLI from any consumer directory; JSON on stdout."""
import json
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]

if __name__ == "__main__":
    env = dict(os.environ, LOOM_DEV_CWD=os.getcwd())
    result = subprocess.run(["mix", "loom.dev", *sys.argv[1:]],
                            cwd=ROOT / "packages/loom_authoring", env=env,
                            text=True, stdout=subprocess.PIPE)
    lines = result.stdout.splitlines()
    # Build and logger messages remain visible on stderr; the CLI response is JSON.
    for line in lines[:-1]:
        print(line, file=sys.stderr)
    if lines:
        try:
            json.loads(lines[-1])
            print(lines[-1])
        except ValueError:
            print(lines[-1], file=sys.stderr)
    sys.exit(result.returncode)
