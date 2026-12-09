#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""PG-8.1: frozen legacy inputs and offline SQL import with Mnesia unavailable."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from check_d3_release import ROOT
from legacy_fixture import materialize, authority, FIXTURES, sha256
from postgres_persistent import PersistentPostgres


def otp_without_mnesia(directory):
    installed = Path(subprocess.check_output(['erl','+S','2:2','-noshell','-eval',
        'io:put_chars(code:root_dir()),halt().'], text=True))
    directory.mkdir()
    (directory/'bin').mkdir()
    (directory/'lib').mkdir()
    for source in (installed/'bin').iterdir():
        target=directory/'bin'/source.name
        if source.name in ('erl','escript'):
            shutil.copy2(source,target)
        else:
            target.symlink_to(source)
    for source in installed.iterdir():
        if source.name.startswith('erts-') or source.name=='releases':
            (directory/source.name).symlink_to(source,target_is_directory=True)
    for source in (installed/'lib').iterdir():
        if not source.name.startswith('mnesia-'):
            (directory/'lib'/source.name).symlink_to(source,target_is_directory=True)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output',type=Path,required=True)
    args=parser.parse_args()
    os.umask(0o077)
    fixture=PersistentPostgres(args.output,'PG-8.1 frozen offline importer')
    try:
        fixture.run('native-build',['rebar3','compile'])
        with tempfile.TemporaryDirectory(prefix='loom-frozen-import-') as scratch:
            scratch=Path(scratch)
            fixtures=scratch/'fixtures'
            catalog=materialize(fixtures)
            assert sha256(ROOT/'tools/legacy_mnesia_export/export.escript')==catalog['exporter_sha256']
            assert sha256(ROOT/'tools/legacy_mnesia_export/generate_fixtures.py')==catalog['generator_sha256']
            fixture.scenario('sealed fixture archive and all variants verified',variants=len(catalog['variants']),
                archive_sha256=catalog['archive_sha256'],runtime_revision=catalog['runtime_revision'])
            # Offline tooling must remain outside native application/package output.
            tool_modules={p.stem for p in (ROOT/'tools/postgres_import').glob('*.erl')}
            for app in (ROOT/'_build/default/lib').glob('loom*'):
                assert not tool_modules.intersection(p.stem for p in (app/'ebin').glob('*.beam'))
            otp=scratch/'otp'
            otp_without_mnesia(otp)
            env=dict(ERL_ROOTDIR=str(otp),PATH=str(otp/'bin')+os.pathsep+os.environ['PATH'],
                     LOOM_PG8_FROZEN_TEST='1',LOOM_PG8_ROOT=str(ROOT))
            probe=['escript','scripts/fixtures/frozen_import.escript']
            fixture.run('mnesia-absent',probe+['probe'],env=env)
            _,port=fixture.start()
            env.update(LOOM_IMPORT_HOST='127.0.0.1',LOOM_IMPORT_PORT=str(port),
                LOOM_IMPORT_DATABASE='loom_pg6_fixture',LOOM_IMPORT_USERNAME='loom_migrator',
                LOOM_IMPORT_PASSWORD=fixture.admin,LOOM_IMPORT_TLS='local')
            fixture.run('schema-without-mnesia',probe+['setup'],env=env)
            cli=['python3','scripts/import_postgres_bundle.py']
            def call(name,verb,*extra):
                return json.loads(fixture.run(name,cli+[verb,*map(str,extra)],env=env,timeout=180).stdout)
            variant=fixtures/'migration'
            seal=catalog['variants']['migration']['manifest_sha256']
            args=[variant/'bundle','--migration-id','frozen-fixture','--expected-sha256',seal]
            call('install','install')
            staged=call('stage','stage',*args)
            assert staged['state']=='importing' and not staged['activation_ready']
            assert call('stage-replay','stage',*args)==staged
            call('projection-install','install-projection')
            projected=call('project','project',*args)
            assert projected['projection_complete'] and not projected['activation_ready']
            assert call('projection-replay','project',*args)==projected
            semantic=call('semantic-verify','verify',*args)
            assert semantic['engine_preflight']=='passed'
            call('completion-install','install-completion')
            auth,seal_auth=authority(fixtures,'migration')
            final_args=args+['--authority',auth,'--authority-sha256',seal_auth]
            call('host-state','host',*final_args)
            final=call('final-verify','verify-final',*final_args)
            assert final['activation_ready'] and final['public_view_comparison']=='passed'
            activation=call('activate','activate',*final_args)
            assert activation['state']=='activated'
            assert call('activation-replay','activate',*final_args)==activation
            call('pre-execution-abort','abort',*final_args)
            fixture.run('mnesia-still-absent',probe+['probe'],env=env)
            fixture.scenario('offline stage/project/verify/host/activate/replay/abort without Mnesia',
                source_instances=final['instances'],source_rows=final['source_rows'],
                public_views=final['public_views'],mnesia_available=False)
        fixture.finish()
    except BaseException:
        fixture.report['result']='failed'
        raise
    finally:
        fixture.cleanup()
    print('Frozen legacy import passed:',fixture.output/'report.json')


if __name__=='__main__':
    main()
