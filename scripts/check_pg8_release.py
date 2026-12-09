#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""PG-8 same-candidate functional, import, operating and bounded workload gates.
The deferred PG-6 long tiers/soaks are intentionally not qualified by this runner.
"""
import argparse
import json
import signal
import sys
from pathlib import Path
from check_postgres_release import PostgresRelease, interrupted
from check_d3_release import ROOT, source_digest

class PG8Release(PostgresRelease):
    def check(self):
        self.report.update(phase='PG-8', result='running',
            pending=['PG-6 exact D4 matrix, 1k/10k/100k tiers and three one-hour soaks'],
            scope='runtime removal, complete functional and operating checks, bounded probe')
        self.write()
        for name, script, timeout in [
            ('projection','check_postgres_projection.py',1200),
            ('semantics','check_postgres_semantics.py',1800),
            ('migration','check_postgres_migration.py',1800),
            ('frozen-import','check_frozen_legacy_import.py',900),
        ]:
            self.postgres(name,script,timeout)
        super().check()
        self.report['result']='running'; self.write()
        self.postgres('operations','check_postgres_operations.py',2400)
        self.run('runtime-defaults',[sys.executable,'scripts/check_preview_runtime.py'],timeout=600)
        self.run('pinned-legacy',[sys.executable,'scripts/check_pinned_legacy.py','--output',str(self.output/'pinned-legacy')],timeout=2400)
        assert json.loads((self.output/'pinned-legacy/report.json').read_text())['result']=='passed'
        probe=self.output/'bounded-probe'
        self.run('bounded-probe',[sys.executable,'scripts/check_postgres_load.py','--output',str(probe),
            '--probe','--runs','100','--viewers','1','--seconds','20'],timeout=900)
        evidence=json.loads((probe/'report.json').read_text())
        assert evidence['result']=='passed' and evidence['source_sha256']==self.report['source_sha256']
        assert source_digest()==self.report['source_sha256']
        self.report['result']='passed'
        self.write()

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output',type=Path,required=True)
    args=parser.parse_args()
    args.output.mkdir(parents=True,exist_ok=False)
    run=PG8Release(args.output.resolve())
    previous=signal.signal(signal.SIGTERM,interrupted)
    try:
        run.check()
    except BaseException as error:
        run.report.update(result='failed',error=str(error)); run.write(); raise
    finally:
        signal.signal(signal.SIGTERM,previous)
    print('PG-8 qualification passed:',args.output/'report.json',flush=True)

if __name__=='__main__':
    main()
