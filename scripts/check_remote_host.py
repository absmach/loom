#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Qualify the PostgreSQL remote example in disposable sender/receiver databases."""
import sys
import tempfile
from pathlib import Path
from check_postgres_foundation import main

if __name__ == '__main__':
    if '--output' in sys.argv:
        main(remote=True)
    else:
        with tempfile.TemporaryDirectory(prefix='loom-remote-postgres-') as scratch:
            sys.argv += ['--output', str(Path(scratch) / 'evidence')]
            main(remote=True)
