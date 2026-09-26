#!/usr/bin/env python3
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
    parser.add_argument('--timeline-only', action='store_true')
    args = parser.parse_args()
    output = args.output
    with socket.socket() as listener:
        listener.bind(('127.0.0.1', 0))
        port = listener.getsockname()[1]
    base = f'http://127.0.0.1:{port}'
    env = dict(os.environ, PHX_SERVER='true', PORT=str(port), MIX_ENV='dev', LOOM_DEMO_SEED='true')
    with (output / 'dashboard-browser-host.log').open('w') as log:
        host = subprocess.Popen(['mix', 'run', '--no-halt'], cwd=HOST, env=env,
                                stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            deadline = time.monotonic() + 60
            while True:
                try:
                    # Endpoint starts before all scopes finish seeding. Wait for
                    # each fixture before the browser freezes its creation range.
                    ready = True
                    for route, title in [('/loom', 'Product brief'),
                                         ('/loom?workspace=review', 'Review queue'),
                                         ('/loom?workspace=sandbox', 'Sandbox draft')]:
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
