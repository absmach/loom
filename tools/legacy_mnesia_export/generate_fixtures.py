#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Offline-only fixture regeneration with the pinned pre-removal runtime and OTP 29.

Never reads a running deployment. Requires existing cached Mix/rebar dependencies.
Normal importer checks consume the sealed fixture archive, not this generator.
"""
import argparse
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[2]
PIN = '75e30560f143f8fb9947a4a4ea5e4ba64604200f'
LAYOUT_PIN = 'adaa9f7c77dd732fc5bd2808b8b987811c61882c'
HOST = Path('examples/dashboard_host')


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True, help='New directory; never overwritten')
    args = parser.parse_args()
    os.umask(0o077)
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    env = {k: v for k, v in os.environ.items() if not k.startswith(('LOOM_', 'RELEASE_', 'MIX_', 'ERL_'))}
    env.update(ERL_FLAGS='+S 4:4', MIX_ENV='dev', PHX_SERVER='false', LOOM_STORAGE='mnesia', LOOM_PG_STAGING_TEST='1')
    with tempfile.TemporaryDirectory(prefix='loom-pinned-legacy-') as scratch:
        scratch = Path(scratch)
        checkout = scratch / 'runtime'
        checkout.mkdir()
        archive = subprocess.check_output(['git', 'archive', PIN], cwd=ROOT)
        with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
            tar.extractall(checkout, filter='data')
        # Only dependency caches are reused. Pinned Loom sources compile in isolation.
        assert (ROOT/HOST/'mix.lock').read_bytes() == (checkout/HOST/'mix.lock').read_bytes()
        shutil.copytree(ROOT/HOST/'deps', checkout/HOST/'deps')
        for dep in ('epgsql', 'pooler'):
            shutil.copytree(ROOT/'_build/default/lib'/dep, checkout/'_build/default/lib'/dep)
        payload = scratch / 'payload'
        payload.mkdir()
        metadata = dict(format=1, runtime_revision=PIN, layout_revision=LAYOUT_PIN, otp_release='29',
                        generator_sha256=digest(Path(__file__)),
                        exporter_sha256=digest(checkout/'tools/legacy_mnesia_export/export.escript'),
                        synthetic=True, variants={}, files={})

        def run(name, command, extra=None, cwd=checkout):
            with (output/(name+'.log')).open('w') as log:
                subprocess.run(list(map(str, command)), cwd=cwd, env=env | (extra or {}),
                               stdout=log, stderr=subprocess.STDOUT, check=True, timeout=240)
            print('PASS', name, flush=True)

        run('native-build', ['rebar3', 'compile'])
        backups = {}
        for name, migration in [('base',False), ('migration',True)]:
            source = scratch / name
            source.mkdir()
            (source/'.restore-fixture').write_text('disposable restore qualification\n')
            run(name+'-backup', ['mix','run','--no-start','scripts/qualify_restore.exs','backup'],
                dict(LOOM_MNESIA_DIR=str(source/'source'),LOOM_RESTORE_FIXTURE_ROOT=str(source),
                     LOOM_PG_MIGRATION_TEST='1' if migration else '0'), checkout/HOST)
            backups[name] = source/'host.backup'
            if migration:
                (payload/'source').mkdir()
                shutil.copy2(source/'manifest.term',payload/'source/manifest.term')
                (payload/'source/.restore-fixture').write_text('disposable restore qualification\n')
        for name, script, mode in [('projection','projection_backup.escript',None),
                                   ('semantic','semantic_backup.escript','extras')]:
            target = scratch/(name+'.backup')
            run(name+'-backup', ['escript',checkout/'scripts/fixtures'/script,
                *([mode] if mode else []),backups['base'],target])
            backups[name]=target
        for group, modes, script in [
            ('projection',['orphan','unknown','oversize'],'projection_backup.escript'),
            ('semantic',['digest','identity','status','graph','input','result','receipt','control',
                         'schedule','counter','provenance','report','retry','setting'],'semantic_backup.escript'),
            ('migration',['signature','schedule'],'migration_corruption.escript')]:
            for mode in modes:
                name=group+'-'+mode
                target=scratch/(name+'.backup')
                run(name+'-backup',['escript',checkout/'scripts/fixtures'/script,mode,backups[group],target])
                backups[name]=target
        for name, backup in backups.items():
            target=payload/name
            target.mkdir()
            hosts=scratch/'hosts.json'
            hosts.write_text(json.dumps({table:'dashboard-v1' if name.startswith('migration') else 'dashboard-fixture-v1'
                for table in ['dashboard_host_drafts','dashboard_host_effect_receipts',
                              'dashboard_host_remote_submissions','restore_fixture_host_settings']}))
            run(name+'-export',['escript',checkout/'tools/legacy_mnesia_export/export.escript',backup,target/'bundle',hosts])
            seal=(target/'bundle/manifest.sha256').read_text()
            run(name+'-verify',['python3',checkout/'scripts/legacy_bundle.py',target/'bundle','--expected-sha256',seal])
            metadata['variants'][name]=dict(manifest_sha256=seal,source_sha256=digest(backup))
            if name.startswith('migration'):
                authority=target/'authority.json'
                run(name+'-authority',['escript',checkout/'scripts/fixtures/migration_authority.escript',backup,target/'bundle',authority])
                # This template grants no deployment authority. Tests explicitly mint a
                # short-lived declaration for an isolated fixture and its PUBLIC test key.
                declaration=json.loads(authority.read_text())
                declaration.update(receipt_key_file='receipt.key',expires_at_unix_ms=0)
                authority.write_text(json.dumps(declaration,indent=2)+'\n')
        # Preserve an independent native projection oracle, decoded from the source
        # backup before comparison with SQL, for the later harness conversion.
        oracle=scratch/'oracle.escript'
        oracle.write_text('''-mode(compile).
main([Source,Target])->
 {ok,Rows}=mnesia:traverse_backup(Source,mnesia_backup,unused,read_only,
   fun(R,A)->{[],[R|A]} end,[]),
 ok=file:write_file(Target,term_to_binary(lists:reverse(Rows),[deterministic])).
''')
        run('projection-oracle',['escript',oracle,backups['projection'],payload/'projection/source-rows.term'])
        with zipfile.ZipFile(output/'fixtures.zip','w',compression=zipfile.ZIP_DEFLATED,compresslevel=9) as archive:
            for file in sorted(payload.rglob('*')):
                if not file.is_file():
                    continue
                name=file.relative_to(payload).as_posix()
                metadata['files'][name]=dict(bytes=file.stat().st_size,sha256=digest(file))
                info=zipfile.ZipInfo(name,date_time=(1980,1,1,0,0,0))
                info.external_attr=0o100600 << 16
                info.compress_type=zipfile.ZIP_DEFLATED
                archive.writestr(info,file.read_bytes(),compresslevel=9)
        metadata['archive_sha256']=digest(output/'fixtures.zip')
        (output/'catalog.json').write_text(json.dumps(metadata,indent=2,sort_keys=True)+'\n')
    print('Generated synthetic fixtures:',output,flush=True)


if __name__ == '__main__':
    main()
