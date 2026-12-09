#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Exercise preview database lifecycle on a new, isolated persistent database."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from preview_postgres import IMAGE, ROOT, configuration, inspect, run


def main():
    (ROOT / '_build').mkdir(exist_ok=True)
    state = Path(tempfile.mkdtemp(prefix='preview-db-check-', dir=ROOT / '_build'))
    config = None
    checks = []

    def cli(command, expected=0):
        result = subprocess.run([sys.executable, str(ROOT / 'scripts/preview_postgres.py'),
                                 command, '--state', str(state)], capture_output=True, text=True, timeout=180)
        for name in ('admin.password', 'runtime.password'):
            if (state / name).exists():
                assert (state / name).read_text().strip() not in result.stdout + result.stderr
        assert result.returncode == expected, f'{command}: unexpected exit {result.returncode}'
        return result.stdout

    def sql(statement, expected=0):
        env = dict(os.environ, PGPASSWORD=(state / 'runtime.password').read_text().strip())
        result = subprocess.run(['docker', 'exec', '-i', '-e', 'PGPASSWORD', config['container'],
                                 'psql', '-X', '-qAt', '-h', '127.0.0.1', '-U', 'loom_runtime',
                                 '-d', 'loom_preview', '-v', 'ON_ERROR_STOP=1'],
                                input=statement, env=env, capture_output=True, text=True, timeout=30)
        assert result.returncode == expected, 'Unexpected runtime SQL result'
        return result.stdout.strip()

    def passed(name):
        checks.append(name)
        print('PASS', name, flush=True)

    try:
        cli('init')
        config = configuration(state)
        credentials = [(state / name).read_bytes() for name in ('admin.password', 'runtime.password')]
        cli('init', expected=1)
        assert credentials == [(state / name).read_bytes() for name in ('admin.password', 'runtime.password')]
        passed('reinitialization refuses to overwrite credentials')
        cli('start')
        first = inspect(config)
        cli('start')
        assert inspect(config)['id'] == first['id']
        passed('repeated start preserves owned container')
        cli('prepare')
        cli('prepare')
        passed('fresh and repeated core/host schema setup with runtime access')
        assert sql("SELECT current_setting('fsync'), current_setting('synchronous_commit'), current_setting('full_page_writes')") == 'on|on|on'
        sql("CREATE TABLE public.preview_forbidden(id integer);", expected=3)
        sql("UPDATE loom.schema_migrations SET version=version;", expected=3)
        sql("INSERT INTO public.dashboard_host_drafts VALUES (decode('abcd','hex'),decode('012345','hex'));")
        passed('durability enabled; runtime writes allowed and DDL/migration writes denied')
        cli('stop')
        assert not inspect(config)['running']
        cli('prepare', expected=1)
        cli('start')
        assert inspect(config)['id'] == first['id']
        assert sql("SELECT encode(output,'hex') FROM public.dashboard_host_drafts WHERE operation_key=decode('abcd','hex')") == '012345'
        passed('stop/start preserves data and identity; stopped preparation fails')
        secret = state / 'runtime.password'
        secret.chmod(0o644)
        try:
            cli('start', expected=1)
        finally:
            secret.chmod(0o600)
        original = secret.read_bytes()
        secret.write_text('invalid\n')
        try:
            cli('start', expected=1)
        finally:
            secret.write_bytes(original)
        passed('unsafe credential permissions and malformed credentials rejected')
        manifest = state / 'manifest.json'
        original_manifest = manifest.read_text()
        changed = json.loads(original_manifest)
        changed['port'] += 1
        manifest.write_text(json.dumps(changed))
        try:
            cli('stop', expected=1)
            assert inspect(config)['running']
        finally:
            manifest.write_text(original_manifest)
        passed('configuration mismatch cannot stop a container')
        cli('prepare')
    finally:
        # Only the uniquely owned test tree/container created above is removed.
        if config and inspect(config):
            run(['docker', 'rm', '-f', config['container']])
        if (state / 'postgres').exists():
            run(['docker', 'run', '--rm', '-v', str(state / 'postgres') + ':/owned', IMAGE,
                 'sh', '-c', 'rm -rf /owned/* /owned/.[!.]* /owned/..?*'])
            (state / 'postgres').rmdir()
        shutil.rmtree(state)
    print(json.dumps(dict(result='passed', checks=checks, cleanup='passed'), indent=2))


if __name__ == '__main__':
    main()
