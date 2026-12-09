#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Qualify the dashboard product using a unique disposable PostgreSQL project."""
import argparse
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import time
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / 'examples/dashboard_host'


def free_port():
    with socket.socket() as listener:
        listener.bind(('127.0.0.1', 0))
        return listener.getsockname()[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--tests', nargs='*', default=[], help='Optional focused host test files')
    args = parser.parse_args()
    os.umask(0o077)
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    port, webport = free_port(), free_port()
    admin, runtime = secrets.token_hex(24), secrets.token_hex(24)
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(('LOOM_', 'MIX_', 'PG'))
           and k not in ('DEBUG', 'REBAR_PROFILE', 'ERL_LIBS')}
    env.update(ERL_FLAGS='+S 4:4', LOOM_PG_PORT=str(port),
               LOOM_PG_MIGRATOR_PASSWORD=admin, LOOM_PG_RUNTIME_PASSWORD=runtime,
               LOOM_PG_TEST_PORT=str(port), LOOM_PG_TEST_MIGRATOR_PASSWORD=admin,
               LOOM_PG_TEST_RUNTIME_PASSWORD=runtime)
    compose = ['docker', 'compose', '-p', 'loom-product-' + secrets.token_hex(6),
               '-f', str(ROOT / 'examples/postgres/compose.yaml')]
    key = output / 'receipt.key'
    key.write_text(secrets.token_hex(32))
    env.update(LOOM_PG_DASHBOARD_TEST='1', LOOM_STORAGE='postgres',
               LOOM_PG_HOST='127.0.0.1', LOOM_PG_USERNAME='loom_runtime',
               LOOM_PG_PASSWORD=runtime, LOOM_PG_TLS='local',
               LOOM_PG_DATABASE='loom_pg4_dashboard_test',
               LOOM_RECEIPT_KEY_FILE=str(key), LOOM_DEMO_SEED='false',
               PHX_SERVER='false', MIX_ENV='dev')
    report = {'result': 'running', 'steps': [], 'host_tests': args.tests or ['all']}

    def save():
        (output / 'report.json').write_text(json.dumps(report, indent=2) + '\n')

    def run(name, command, cwd=ROOT):
        print('START', name, flush=True)
        started = time.monotonic()
        result = subprocess.run(command, cwd=cwd, env=env, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, timeout=1800)
        safe = result.stdout.replace(admin, '[REDACTED]').replace(runtime, '[REDACTED]')
        (output / (name + '.log')).write_text(safe)
        report['steps'].append({'name': name, 'passed': result.returncode == 0,
                                'seconds': round(time.monotonic() - started, 2)})
        save()
        if result.returncode:
            raise RuntimeError(f'{name} failed; inspect {output / (name + ".log")}')
        print('PASS', name, flush=True)

    process = None
    host_log = None

    def start_host(name):
        nonlocal process, host_log
        host_log = (output / (name + '.log')).open('w')
        process = subprocess.Popen(['mix', 'run', '--no-halt'], cwd=HOST, env=env,
                                   stdout=host_log, stderr=subprocess.STDOUT)
        deadline = time.monotonic() + 90
        while time.monotonic() < deadline:
            try:
                with urllib.request.urlopen(f'http://127.0.0.1:{webport}/loom/overview', timeout=2) as response:
                    if 'overview-page' in response.read().decode():
                        return
            except Exception:
                pass
            if process.poll() is not None:
                raise RuntimeError(f'Host exited; inspect {name}.log')
            time.sleep(.2)
        raise RuntimeError(f'Host not ready; inspect {name}.log')

    def stop_host():
        nonlocal process, host_log
        if process:
            process.terminate()
            try:
                process.wait(timeout=20)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=10)
            process = None
        if host_log:
            host_log.close()
            host_log = None

    try:
        run('assets', ['npm', 'run', 'build'], ROOT / 'packages/loom_dashboard')
        run('compile-native-tests', ['rebar3', 'eunit', '--module=loom_cron_tests'])
        run('database', compose + ['up', '-d', '--wait'])
        for suffix in ('test', 'retention', 'recovery', 'retry', 'scheduled_retry',
                       'repair', 'recurring', 'browser', 'lifecycle', 'package'):
            run('create-' + suffix, compose + ['exec', '-T', 'postgres', 'psql',
                '-U', 'loom_migrator', '-d', 'loom_pg1', '-v', 'ON_ERROR_STOP=1',
                '-c', 'CREATE DATABASE loom_pg4_dashboard_' + suffix])
        run('compile', ['mix', 'compile', '--warnings-as-errors'], HOST)
        run('migrate', ['mix', 'run', '--no-start', '-r', 'scripts/database.exs',
                        '-e', 'DashboardHost.TestDatabase.prepare()'], HOST)
        run('native-schedules', ['mix', 'run', '--no-start',
                                'scripts/verify_product_schedules.exs'], HOST)
        env['MIX_ENV'] = 'test'
        run('tests', ['mix', 'test'] + args.tests, HOST)
        env.update(MIX_ENV='dev', PHX_SERVER='true', PORT=str(webport),
                   LOOM_DEMO_SEED='true', LOOM_PG_DATABASE='loom_pg4_dashboard_browser',
                   LOOM_DASHBOARD_URL=f'http://127.0.0.1:{webport}',
                   LOOM_SCREENSHOTS=str(output / 'screenshots'))
        start_host('browser-host')
        run('browser-shell', ['node', 'scripts/check_dashboard_shell.cjs'])
        run('browser-design', ['node', 'scripts/check_dashboard_design.cjs'])
        run('browser-product', ['node', 'scripts/check_dashboard_product.cjs'])
        env['LOOM_SCREENSHOTS'] = str(output / 'dashboard')
        run('browser-regression', ['node', 'scripts/check_dashboard_browser.cjs'])
        stop_host()
        env['LOOM_DEMO_SEED'] = 'false'
        env['LOOM_SCREENSHOTS'] = str(output / 'screenshots')
        start_host('restart-host')
        run('browser-restart', ['node', 'scripts/check_dashboard_product_restart.cjs'])
        report['result'] = 'passed'
    finally:
        stop_host()
        cleanup = subprocess.run(compose + ['down', '--volumes', '--remove-orphans'],
                                 env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        key.unlink(missing_ok=True)
        report['cleanup_passed'] = cleanup.returncode == 0
        if report['result'] != 'passed':
            report['result'] = 'failed'
        save()
    print(f'Product qualification passed. Evidence: {output}')


if __name__ == '__main__':
    main()
