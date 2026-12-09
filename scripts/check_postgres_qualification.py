#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""All PG-6 gates, sequentially, against one unchanged source candidate."""
import argparse
import json
from pathlib import Path
import signal
import sys

from check_d3_release import Qualification, ROOT, source_digest
from check_postgres_release import interrupted


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    q = Qualification(args.output.resolve())
    q.report.update(phase='PG-6', qualification=False, gates=[])
    q.write()
    previous = signal.signal(signal.SIGTERM, interrupted)
    try:
        gates = [
            ('functional', 'check_postgres_release.py', [], 14400),
            ('operations', 'check_postgres_operations.py', [], 3600),
        ]
        gates += [(f'd4-{runs}-{viewers}', 'check_postgres_load.py',
                   ['--baseline', '--runs', str(runs), '--viewers', str(viewers), '--seconds', '20'], 3600)
                  for runs, viewers in [(100, 1), (1000, 0), (1000, 8)]]
        gates += [(f'soak-{runs}', 'check_postgres_load.py', ['--runs', str(runs)], runs * 2 + 7200)
                  for runs in [1000, 10000, 100000]]
        for name, script, options, timeout in gates:
            output = q.output / name
            q.run(name, [sys.executable, str(ROOT / 'scripts' / script), '--output', str(output), *options], timeout=timeout)
            report = json.loads((output / 'report.json').read_text())
            if report['result'] != 'passed' or report['source_sha256'] != q.report['source_sha256']:
                raise RuntimeError(name + ': gate did not pass on the same candidate')
            if script == 'check_postgres_load.py':
                if not all(report['checks'].values()):
                    raise RuntimeError(name + ': failed workload budget')
                expected = {'restart_readiness', 'cohort_logical_restore'}
                observed = {s['name'] for s in report['scenarios'] if s['result'] == 'passed'}
                if not expected <= observed:
                    raise RuntimeError(name + ': missing restart/restore evidence')
            if script != 'check_postgres_release.py':
                cleaned = {s['name'] for s in report['steps'] if s['result'] == 'passed'}
                if not {'cleanup', 'disk-cleanup'} <= cleaned:
                    raise RuntimeError(name + ': missing persistent fixture cleanup')
            q.report['gates'].append(dict(name=name, result='passed', report=str(output.relative_to(q.output) / 'report.json')))
            q.write()
        if source_digest() != q.report['source_sha256'] or len(q.report['gates']) != 8:
            raise RuntimeError('Incomplete matrix or source changed during qualification')
        q.report.update(result='passed', qualification=True)
        q.write()
    except BaseException as error:
        for step in q.report['steps']:
            if step['result'] == 'running':
                step['result'] = 'failed'
        q.report.update(result='failed', error=str(error))
        q.write()
        raise
    finally:
        signal.signal(signal.SIGTERM, previous)
    print('PG-6 passed:', q.output / 'report.json', flush=True)


if __name__ == '__main__':
    main()
