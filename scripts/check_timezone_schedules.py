#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Bounded batch-2 checks, two cold VMs and one owned PostgreSQL database."""
import argparse
from postgres_persistent import PersistentPostgres, ROOT, HOST


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--output', required=True)
    args = p.parse_args()
    fixture = PersistentPostgres(args.output, 'batch2-timezone-scheduling')
    try:
        fixture.start()
        fixture.run('calendar', ['rebar3', 'eunit', '--module=loom_cron_tests,loom_timezone_tests'], cwd=ROOT)
        fixture.run('sdk', ['mix', 'test', 'test/schedule_test.exs'], cwd=ROOT/'packages/loom_elixir', env={'MIX_ENV': 'test'})
        fixture.run('http', ['mix', 'test', 'test/control_test.exs'], cwd=ROOT/'packages/loom_server', env={'MIX_ENV': 'test'})
        for mode in ['first', 'second']:
            fixture.fixture('cold-vm-'+mode, 'qualify_timezone_schedules.exs', mode)
        fixture.run('dashboard', ['mix', 'test', 'test/schedules_test.exs'], cwd=HOST, env={'MIX_ENV': 'test'})
        fixture.scenario('timezone-recovery', cold_vms=2, schema_upgrade='14 -> 15',
                         checks=['fold identities', 'overlap', 'pause/resume catchup', 'skip', 'cursor replay'])
        fixture.finish()
    except BaseException:
        fixture.report["result"] = "failed"
        fixture.write()
        raise
    finally:
        fixture.cleanup()


if __name__ == '__main__':
    main()
