#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Backup/restore only the explicitly owned disposable native-test database."""
import os
from pathlib import Path
import subprocess
import sys

native = os.environ.get('LOOM_PG_NATIVE_TEST') == '1'
assert native or os.environ.get('LOOM_PG_DASHBOARD_TEST') == '1'
database = 'loom_pg3' if native else 'loom_pg4_dashboard_recurring'
container = os.environ['LOOM_PG_TEST_CONTAINER']
assert container and all(c in '0123456789abcdef' for c in container)
mode, name = sys.argv[1:]
path = Path(name).resolve()
assert path.parent.name.startswith('loom-') and path.parent.parent == Path('/tmp')
# The container ID comes from this runner's unique Compose project, never preview.
command = ['docker', 'exec', '-i', container]
if mode == 'backup':
    with path.open('xb') as output:
        subprocess.run(command + ['pg_dump', '-U', 'loom_migrator', '-d', database, '-Fc'],
                       stdout=output, check=True, timeout=45)
elif mode == 'restore':
    with path.open('rb') as source:
        subprocess.run(command + ['pg_restore', '-U', 'loom_migrator', '-d', database,
                       '--clean', '--if-exists', '--exit-on-error'], stdin=source, check=True, timeout=45)
else:
    raise ValueError(mode)
