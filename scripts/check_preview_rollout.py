#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Verify the owned PG-7 preview on a temporary port; retain one smoke workflow.

No database preparation, seeding, migration, reset, or selected-preview cutover.
Evidence and failed partial state are retained. Use --resume OUTPUT to repeat
restart/browser verification of an existing complete replay.term checkpoint.
"""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

from check_d3_release import source_digest, stop
from preview_host import runtime_environment
from preview_postgres import DEFAULT_STATE, HOST, ROOT, configuration, inspect, run


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--state', type=Path, default=DEFAULT_STATE)
    parser.add_argument('--port', type=int, default=4116)
    parser.add_argument('--resume', type=Path)
    args = parser.parse_args()
    if not 1 <= args.port <= 65535 or args.port == 4115:
        raise RuntimeError('Use a separate verification port, never selected preview port 4115')
    os.umask(0o077)
    state = args.state.resolve()
    if state.stat().st_mode & 0o077 or state.stat().st_uid != os.getuid():
        raise RuntimeError('State directory must be owned by this user with mode 0700')
    # Reserve no existing listener, and hold the database launcher's lock throughout.
    with socket.socket() as listener:
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(('127.0.0.1', args.port))
    with (state / '.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        database = configuration(state)
        container = inspect(database)
        if not container or not container['running']:
            raise RuntimeError('Prepared preview database is not running')
        # Read-only administrative schema evidence; host VMs receive runtime credentials only.
        host_schema = run(['docker', 'exec', database['container'], 'psql', '-X', '-qAt',
            '-U', database['admin_role'], '-d', database['database'], '-c',
            "SELECT version,encode(checksum,'hex') FROM public.dashboard_host_schema_migrations ORDER BY version"])
        checksums = [hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted((HOST / 'priv/postgres').glob('*.sql'))]
        expected_checksum = '\n'.join(f'{i}|{digest}' for i, digest in enumerate(checksums, 1))
        assert host_schema == expected_checksum, 'Host schema checksum mismatch'
        env = runtime_environment(state, database, args.port)
        output = args.resume.resolve() if args.resume else Path(tempfile.mkdtemp(prefix='loom-pg7-step3-'))
        if args.resume and not (output / 'replay.term').is_file():
            raise RuntimeError('Resume requires an existing replay checkpoint')
        selected = Path('/tmp/loom-dashboard-current-preview.json')
        selected_bytes = selected.read_bytes() if selected.exists() else None
        report = dict(result='running', source_sha256=source_digest(),
            revision=subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip(),
            host_schema=len(checksums), host_schema_sha256=checksums,
            database=database, container=container, url=f'http://127.0.0.1:{args.port}/loom',
            selected_preview=json.loads(selected_bytes) if selected_bytes else None,
            output=str(output), phases=[], temporary_hosts_stopped=False)

        def save():
            (output / 'report.json').write_text(json.dumps(report, indent=2) + '\n')

        save()
        print(f'Evidence: {output}', flush=True)
        try:
            for phase in (['restart'] if args.resume else ['create', 'restart']):
                ready = output / f'{phase}.json'
                ready.unlink(missing_ok=True)
                command = ['mix', 'run', '--no-halt', 'scripts/verify_preview.exs', phase, str(output)]
                with (output / f'{phase}-host.log').open('w') as log:
                    host = subprocess.Popen(command, cwd=HOST, env=env, stdout=log,
                        stderr=subprocess.STDOUT, start_new_session=True)
                    try:
                        deadline = time.monotonic() + 90
                        while not ready.exists():
                            if host.poll() is not None or time.monotonic() > deadline:
                                raise RuntimeError(f'{phase} host verification failed; inspect {phase}-host.log')
                            time.sleep(.1)
                        with urllib.request.urlopen(report['url'], timeout=5) as response:
                            assert response.status == 200
                        with (output / f'{phase}-browser.log').open('w') as browser_log:
                            subprocess.run(['node', 'scripts/check_preview_browser.cjs',
                                f'http://127.0.0.1:{args.port}', str(output), phase],
                                cwd=ROOT, env=env, stdout=browser_log, stderr=subprocess.STDOUT,
                                check=True, timeout=90)
                        report['phases'].append(dict(phase=phase, pid=host.pid, command=command,
                            sdk=json.loads(ready.read_text()),
                            browser=json.loads((output / f'{phase}-browser.json').read_text())))
                        save()
                        print(f'PASS {phase}: SDK, receipts, retained rows and browser', flush=True)
                    finally:
                        stop(host)
                    # Require a graceful SIGTERM shutdown, not the stop helper's kill fallback.
                    report['phases'][-1]['exit_code'] = host.returncode
                    if '[error]' in (output / f'{phase}-host.log').read_text():
                        raise RuntimeError(f'{phase} host logged an error')
                    if host.returncode not in (0, -15):
                        raise RuntimeError(f'{phase} host did not stop gracefully ({host.returncode})')
            assert source_digest() == report['source_sha256'], 'Source changed during verification'
            if selected_bytes is not None:
                assert selected.read_bytes() == selected_bytes, 'Selected preview manifest changed'
            report.update(result='passed', temporary_hosts_stopped=True,
                          selected_preview_unchanged=True)
        except Exception as error:
            report.update(result='failed', error=str(error))
            raise
        finally:
            save()
        print(json.dumps(dict(result=report['result'], output=str(output)), indent=2))


if __name__ == '__main__':
    main()
