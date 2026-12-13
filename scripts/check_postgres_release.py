#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""PG-6.1 functional PostgreSQL release qualification on one unchanged candidate.

Uses only disposable databases and local fake workers. Child gates own and clean
up their database projects. Backup/PITR, persistent-media failure drills, workload
benchmarks and the live preview rollout have separate acceptance gates.
"""
import argparse
import json
from pathlib import Path
import signal
import sys

from check_d3_release import Qualification, ROOT, source_digest


class PostgresRelease(Qualification):
    def __init__(self, output):
        super().__init__(output)
        self.env['ERL_FLAGS'] = '+S 4:4'
        self.report.update(phase='PG-6.1', backend='postgres',
                           scope='functional release, consumers and host integration',
                           pending=['PG-6 long workload tiers and final full workload qualification'],
                           postgres_gates=[])
        self.write()

    def postgres(self, name, script, timeout):
        output = self.output / name
        self.run(name, [sys.executable, str(ROOT / 'scripts' / script), '--output', str(output)],
                 timeout=timeout)
        report = json.loads((output / 'report.json').read_text())
        if report['result'] != 'passed' or report['source_sha256'] != self.report['source_sha256']:
            raise RuntimeError(name + ': child qualification did not pass on the same source')
        if not any(s['name'] == 'cleanup' and s['result'] == 'passed' for s in report['steps']):
            raise RuntimeError(name + ': missing successful database cleanup')
        self.report['postgres_gates'].append(dict(name=name, report=str(output.relative_to(self.output) / 'report.json'),
            phase=report['phase'], image=report['image'], result=report['result']))
        self.write()

    def check(self):
        previous_gates = len(self.report['postgres_gates'])
        self.run('toolchain', ['elixir', '--version'])
        self.run('architecture', [sys.executable, 'scripts/check_architecture.py'])
        self.run('whitespace', ['git', 'diff', '--check'])
        self.fresh_xref()
        self.run('native-contracts', ['rebar3', 'eunit',
            '--module=loom_protocol_tests,loom_job_sup_tests,loom_query_projection_tests,loom_store_generic_tests'])
        for name, path in [('sdk', 'packages/loom_elixir'), ('code', 'packages/loom_code'),
                           ('dashboard', 'packages/loom_dashboard'), ('remote', 'examples/remote_host'),
                           ('host', 'examples/dashboard_host'), ('embedded', 'examples/embedded_host')]:
            # A lock file changed since the last fetch leaves the old dependencies,
            # which Mix refuses: fetch what each project's lock names first.
            self.run(name + '-deps', ['mix', 'deps.get'], cwd=ROOT / path)
            files = ['mix.exs'] + sorted(str(p.relative_to(ROOT / path))
                for folder in ('lib', 'test', 'config', 'scripts') for p in (ROOT / path / folder).rglob('*')
                if p.suffix in ('.ex', '.exs', '.heex'))
            self.run(name + '-format', ['mix', 'format', '--check-formatted', *files], cwd=ROOT / path)
        # Component-only assertions may use explicit ETS fixtures; durable product
        # paths are exercised by the SQL host/coding/browser gates below.
        self.run('dashboard-components', ['mix', 'test'], cwd=ROOT / 'packages/loom_dashboard')
        for name, script, timeout in [
            ('dashboard', 'check_postgres_dashboard.py', 3600),
            ('engine', 'check_postgres_engine.py', 3600),
            ('effects', 'check_postgres_effects.py', 1800),
            ('outbox', 'check_postgres_outbox.py', 1800),
            ('remote', 'check_remote_host.py', 1200),
            ('code', 'check_postgres_code.py', 1800),
            ('embedded', 'check_postgres_embedded.py', 1800),
        ]:
            self.postgres(name, script, timeout)
        if source_digest() != self.report['source_sha256']:
            raise RuntimeError('Candidate source changed during qualification')
        if len(self.report['postgres_gates']) != previous_gates + 7:
            raise RuntimeError('Incomplete PostgreSQL qualification')
        self.report['result'] = 'passed'
        self.write()


def interrupted(signum, _frame):
    # Raising lets the active gate's finally blocks stop its processes and DB.
    raise KeyboardInterrupt('Qualification interrupted by signal ' + str(signum))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True, help='New evidence directory')
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    output = args.output.resolve()
    run = PostgresRelease(output)
    previous = signal.signal(signal.SIGTERM, interrupted)
    print('PG-6.1 evidence:', output, flush=True)
    try:
        run.check()
    except BaseException as error:
        for step in run.report['steps']:
            if step['result'] == 'running':
                step['result'] = 'failed'
        run.report.update(result='failed', error=str(error))
        run.write()
        raise
    finally:
        signal.signal(signal.SIGTERM, previous)
    print('PG-6.1 PostgreSQL functional release qualification passed:', output / 'report.json')


if __name__ == '__main__':
    main()
