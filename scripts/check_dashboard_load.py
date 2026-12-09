#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Qualify real dashboard viewers alongside public SDK writes in disposable PostgreSQL.

No models, preview servers, external receivers, commits or direct store writes.
Requires the existing local toolchain, built assets and Playwright Chromium.
"""
import argparse
import json
import os
from pathlib import Path
import platform
import socket
import subprocess
import tempfile
import time

from check_d3_release import ROOT, HOST, Qualification, source_digest, stop


def wait_file(path, process, timeout):
    deadline = time.monotonic() + timeout
    while not path.exists():
        if process.poll() is not None or time.monotonic() > deadline:
            raise RuntimeError(f"Fixture exited or timed out waiting for {path}; see server.log")
        time.sleep(0.1)
    return json.loads(path.read_text())


def main():
    # Compatibility entry point for the exact D4 profiles on disposable PostgreSQL.
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--profiles', default='100:1,1000:0,1000:8')
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    for item in args.profiles.split(','):
        runs, viewers = map(int, item.split(':'))
        assert (runs, viewers) in [(100,1),(1000,0),(1000,8)]
        subprocess.run(['python3', str(ROOT/'scripts/check_postgres_load.py'),
            '--output', str(args.output/f'runs-{runs}-viewers-{viewers}'),
            '--baseline', '--runs', str(runs), '--viewers', str(viewers), '--seconds', '20'],
            cwd=ROOT, check=True)

if __name__ == '__main__':
    main()
