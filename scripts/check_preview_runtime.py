#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Check PG-7 runtime defaults and file-backed authority in isolated host VMs."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

from preview_postgres import IMAGE, ROOT, HOST, configuration, inspect, run
from preview_host import runtime_environment


def main():
    state = Path(tempfile.mkdtemp(prefix='preview-runtime-check-', dir=ROOT / '_build'))
    database = None
    checks = []

    def cli(script, command, expected=0):
        result = subprocess.run([sys.executable, str(ROOT / 'scripts' / script), command,
                                 '--state', str(state)], capture_output=True, text=True, timeout=180)
        assert result.returncode == expected, f'{script} {command}: unexpected exit {result.returncode}'
        return result

    def boot(mode='accept', overrides=None, missing=()):
        env = runtime_environment(state, database, 4116)
        env['PHX_SERVER'] = 'false'
        env.update(overrides or {})
        for name in missing:
            env.pop(name, None)
        result = subprocess.run(['mix', 'run', '--no-start', 'scripts/check_preview_runtime.exs', mode],
                                cwd=HOST, env=env, capture_output=True, text=True, timeout=60)
        combined = result.stdout + result.stderr
        for name in ('admin.password', 'runtime.password', 'receipt.key'):
            secret = (state / name).read_text().strip()
            assert secret not in combined, 'Secret appeared in host output'
        if mode == 'config-reject':
            assert result.returncode != 0
        else:
            marker = 'PREVIEW_RUNTIME_READY' if mode == 'accept' else 'PREVIEW_RUNTIME_REJECTED'
            assert result.returncode == 0 and marker in combined, combined[-2000:]
        if mode == 'accept':
            return re.search(r'receipt=([0-9a-f]{64})', combined).group(1)

    def passed(name):
        checks.append(name)
        print('PASS', name, flush=True)

    try:
        cli('preview_postgres.py', 'init')
        database = configuration(state)
        cli('preview_postgres.py', 'start')
        cli('preview_postgres.py', 'prepare')
        cli('preview_host.py', 'configure')
        key = (state / 'receipt.key').read_bytes()
        cli('preview_host.py', 'configure')
        assert (state / 'receipt.key').read_bytes() == key
        passed('explicit runtime setup preserves approval authority')
        # Inherited administrative settings must never reach the host environment.
        os.environ['LOOM_PG_ADMIN_PASSWORD'] = 'must-not-reach-host'
        os.environ['LOOM_PG_PASSWORD'] = 'must-not-reach-host'
        os.environ['LOOM_STORAGE'] = 'mnesia'
        first = boot()
        second = boot()
        assert first == second
        passed('PostgreSQL default; runtime role only; no seeding/Mnesia; stable receipt across fresh VMs')
        boot('reject', missing=('LOOM_RECEIPT_KEY_FILE',))
        boot('reject', overrides={'LOOM_RECEIPT_KEY_FILE': str(state / 'absent.key')})
        malformed = state / 'malformed.key'
        malformed.write_text('not-a-key\n')
        malformed.chmod(0o600)
        boot('reject', overrides={'LOOM_RECEIPT_KEY_FILE': str(malformed)})
        malformed.write_text('00' * 32 + '\n')
        malformed.chmod(0o644)
        boot('reject', overrides={'LOOM_RECEIPT_KEY_FILE': str(malformed)})
        passed('missing, malformed and publicly readable approval keys fail startup')
        boot('reject', missing=('LOOM_PG_PASSWORD_FILE',))
        boot('reject', overrides={'LOOM_PG_PASSWORD_FILE': str(state / 'absent.password')})
        malformed.write_text('\n')
        malformed.chmod(0o600)
        boot('reject', overrides={'LOOM_PG_PASSWORD_FILE': str(malformed)})
        boot('config-reject', missing=('LOOM_PG_HOST',))
        boot('config-reject', overrides={'LOOM_STORAGE': 'mnesia'})
        passed('missing credentials, required configuration and legacy storage selection fail startup')
        def admin_sql(statement):
            return run(['docker', 'exec', '-i', database['container'], 'psql', '-X', '-qAt',
                        '-U', 'loom_migrator', '-d', 'loom_preview', '-v', 'ON_ERROR_STOP=1'], input=statement)

        admin_sql('ALTER TABLE public.dashboard_host_drafts RENAME TO saved_drafts;')
        try:
            boot('reject')
            assert admin_sql("SELECT to_regclass('public.dashboard_host_drafts') IS NULL") == 't'
        finally:
            admin_sql('ALTER TABLE public.saved_drafts RENAME TO dashboard_host_drafts;')
        admin_sql('ALTER SCHEMA loom RENAME TO saved_loom;')
        try:
            boot('reject')
            assert admin_sql("SELECT to_regnamespace('loom') IS NULL") == 't'
        finally:
            admin_sql('ALTER SCHEMA saved_loom RENAME TO loom;')
        passed('missing core/host schemas fail without implicit migration')
        cli('preview_postgres.py', 'stop')
        boot('reject')
        cli('preview_postgres.py', 'start')
        assert boot() == first
        passed('database outage fails closed and restart retains approval authority')
        (state / 'receipt.key').write_text('00' * 32 + '\n')
        cli('preview_host.py', 'run', expected=1)
        (state / 'receipt.key').unlink()
        cli('preview_host.py', 'configure', expected=1)
        cli('preview_host.py', 'run', expected=1)
        assert not (state / 'receipt.key').exists()
        (state / 'receipt.key').write_bytes(key)
        (state / 'receipt.key').chmod(0o600)
        passed('lost authority is never silently regenerated')
    finally:
        if database and inspect(database):
            run(['docker', 'rm', '-f', database['container']])
        if (state / 'postgres').exists():
            run(['docker', 'run', '--rm', '-v', str(state / 'postgres') + ':/owned', IMAGE,
                 'sh', '-c', 'rm -rf /owned/* /owned/.[!.]* /owned/..?*'])
            (state / 'postgres').rmdir()
        shutil.rmtree(state)
    print(json.dumps(dict(result='passed', checks=checks, cleanup='passed'), indent=2))


if __name__ == '__main__':
    main()
