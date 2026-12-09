#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Browser qualification on the PostgreSQL runner's disposable dashboard database."""
import argparse
import os
from pathlib import Path
import socket
import subprocess
import time
import urllib.error
import urllib.request

from check_d3_release import stop

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / 'examples/dashboard_host'


def main():
    assert os.environ.get('LOOM_PG_DASHBOARD_TEST') == '1'
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    parser.add_argument('--sessions-only', action='store_true')
    parser.add_argument('--resources-only', action='store_true')
    parser.add_argument('--evidence-only', action='store_true')
    parser.add_argument('--timeline-only', action='store_true')
    parser.add_argument('--attention-only', action='store_true')
    parser.add_argument('--cold-attention', action='store_true', help='Reopen retained attention fixtures without seeding')
    args = parser.parse_args()
    if args.cold_attention and not args.attention_only:
        parser.error('--cold-attention requires --attention-only')
    output = args.output
    with socket.socket() as listener:
        listener.bind(('127.0.0.1', 0))
        port = listener.getsockname()[1]
    base = f'http://127.0.0.1:{port}'
    env = dict(os.environ, PHX_SERVER='true', PORT=str(port), MIX_ENV='dev', LOOM_DEMO_SEED='true')
    command = ['mix', 'run', '--no-halt']
    if args.resources_only:
        (output / 'resources-ready').unlink(missing_ok=True)
        env.update(LOOM_RESOURCES_READY=str(output / 'resources-ready'))
        command = ['mix', 'run', '-r', str(ROOT / 'scripts/dashboard_resources_fixture.exs'), '--no-halt']
    if args.evidence_only:
        (output / 'usage-ready').unlink(missing_ok=True)
        env.update(LOOM_USAGE_READY=str(output / 'usage-ready'))
        command = ['mix', 'run', '-r', str(ROOT / 'scripts/dashboard_usage_fixture.exs'), '--no-halt']
    if args.attention_only:
        (output / 'admission-ready').unlink(missing_ok=True)
        env.update(LOOM_ADMISSION_READY=str(output / 'admission-ready'),
                   LOOM_ADMISSION_FIXTURE=str(output / 'admission-fixture.json'),
                   LOOM_ADMISSION_COLD='1' if args.cold_attention else '0')
        command = ['mix', 'run', '-r', str(ROOT / 'scripts/dashboard_admission_fixture.exs'), '--no-halt']
    if args.cold_attention:
        env.update(LOOM_DEMO_SEED='false', LOOM_ATTENTION_RECOVERY_ONLY='1')
    with (output / 'dashboard-browser-host.log').open('w') as log:
        host = subprocess.Popen(command, cwd=HOST, env=env,
                                stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            deadline = time.monotonic() + 60
            while True:
                try:
                    # Endpoint starts before all scopes finish seeding. Wait for
                    # each fixture before the browser freezes its creation range.
                    ready = (not args.resources_only or (output / 'resources-ready').exists()) and (not args.attention_only or (output / 'admission-ready').exists()) and (not args.evidence_only or (output / 'usage-ready').exists())
                    for route, title in [('/loom', 'Product brief'),
                                         ('/loom?workspace=review', 'Review queue'),
                                         ('/loom?workspace=sandbox', 'Sandbox draft')]:
                        if args.cold_attention and 'sandbox' in route:
                            continue
                        with urllib.request.urlopen(base + route, timeout=2) as response:
                            ready = ready and title in response.read().decode()
                    if ready:
                        break
                except (OSError, urllib.error.URLError):
                    pass
                if host.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError('Dashboard startup failed; see dashboard-browser-host.log')
                time.sleep(0.1)
            browser_env = dict(env, LOOM_DASHBOARD_URL=base, LOOM_CHECK_BUDGET='1',
                               LOOM_SCREENSHOTS=str(output / 'dashboard'))
            checks = ['check_dashboard_timeline.cjs'] if args.timeline_only else [
                'check_dashboard_browser.cjs', 'check_dashboard_timeline.cjs']
            if args.resources_only:
                checks = ['check_dashboard_resources.cjs']
            if args.sessions_only:
                checks = ['check_dashboard_sessions.cjs']
            if args.evidence_only:
                checks = ['check_dashboard_evidence.cjs']
            if args.attention_only:
                checks = ['check_dashboard_attention.cjs', 'check_dashboard_admission.cjs']
            for check in checks:
                browser = subprocess.Popen(['node', 'scripts/' + check],
                                           cwd=ROOT, env=browser_env, start_new_session=True)
                try:
                    if browser.wait(timeout=300):
                        raise RuntimeError('Dashboard browser checks failed: ' + check)
                finally:
                    stop(browser)
        finally:
            stop(host)


if __name__ == '__main__':
    main()
