#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Qualify legacy-only behavior in the frozen pre-removal checkout, never current apps."""
import argparse
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PIN = '75e30560f143f8fb9947a4a4ea5e4ba64604200f'
HOST = Path('examples/dashboard_host')

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    output = args.output.resolve()
    report = dict(runtime_revision=PIN, backend='legacy-pinned-only', result='running', steps=[])
    env = {k:v for k,v in os.environ.items() if not k.startswith(('LOOM_', 'MIX_', 'ERL_', 'RELEASE_'))}
    env.update(ERL_FLAGS='+S 4:4', LOOM_STORAGE='mnesia', PHX_SERVER='false')
    try:
        with tempfile.TemporaryDirectory(prefix='loom-pinned-qualification-') as directory:
            checkout = Path(directory)
            archive = subprocess.check_output(['git', 'archive', PIN], cwd=ROOT)
            with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
                tar.extractall(checkout, filter='data')
            subprocess.run(['git','init','-q'],cwd=checkout,check=True)
            subprocess.run(['git','add','.'],cwd=checkout,check=True)
            subprocess.run(['git','-c','user.name=Legacy fixture','-c','user.email=fixture@localhost',
                '-c','commit.gpgsign=false','commit','-qm','Exact archived legacy runtime '+PIN],cwd=checkout,check=True)
            assert (ROOT/HOST/'mix.lock').read_bytes() == (checkout/HOST/'mix.lock').read_bytes()
            shutil.copytree(ROOT/HOST/'deps', checkout/HOST/'deps')
            for dep in ('epgsql', 'pooler'):
                shutil.copytree(ROOT/'_build/default/lib'/dep, checkout/'_build/default/lib'/dep)
            commands = [
                ('native', ['rebar3','eunit','--module=loom_store_generic_tests,loom_import_tests,loom_effects_mnesia_tests,loom_outbox_mnesia_tests,loom_effects_remote_tests,loom_outbox_remote_tests']),
                ('export', ['python3','scripts/check_legacy_export.py','--output',str(output/'export')]),
                ('source-restore', ['python3','scripts/check_host_restore.py']),
            ]
            for name, command in commands:
                with (output/(name+'.log')).open('w') as log:
                    subprocess.run(command,cwd=checkout,env=env,stdout=log,stderr=subprocess.STDOUT,check=True,timeout=900)
                report['steps'].append(dict(name=name,result='passed'))
                print('PASS pinned',name,flush=True)
            report['result']='passed'
    finally:
        if report['result']=='running': report['result']='failed'
        (output/'report.json').write_text(json.dumps(report,indent=2)+'\n')

if __name__=='__main__':
    main()
