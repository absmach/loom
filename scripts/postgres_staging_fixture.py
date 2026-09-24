#!/usr/bin/env python3
"""Disposable PG-5 staging crash/replay qualification; called by the SQL runner."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

from legacy_bundle import verify
from postgres_commit_proxy import EngineProxy

ROOT = Path(__file__).resolve().parents[1]
NATIVE = ROOT / 'tools/postgres_import/stage.escript'
FIXTURE = ROOT / 'scripts/fixtures/postgres_stage.escript'
CLI = ROOT / 'scripts/import_postgres_bundle.py'


def run(args, env, expected=0, cwd=ROOT):
    result = subprocess.run(list(map(str, args)), cwd=cwd, env=env, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True, timeout=150)
    if result.returncode != expected:
        # Only generated fixture logs; wrapper redacts database credentials.
        print(result.stdout, flush=True)
        raise RuntimeError('Fixture command failed: ' + str(args[1]))
    return result.stdout


def native(env, *args, expected=0):
    output = run(['escript', NATIVE, *args], env, expected)
    return json.loads(output)


def helper(env, mode):
    return run(['escript', FIXTURE, mode], env)


def stop(process):
    if process.poll() is None:
        os.killpg(process.pid, signal.SIGKILL)
    process.wait(timeout=10)


def main():
    assert os.environ.get('LOOM_PG_STAGING_TEST') == '1'
    env = dict(os.environ)
    checks = []
    with tempfile.TemporaryDirectory(prefix='loom-stage-fixture-') as scratch:
        scratch = Path(scratch)
        fixture = scratch / 'source'
        fixture.mkdir()
        (fixture / '.restore-fixture').write_text('disposable restore qualification\n')
        source_env = dict({k: v for k, v in env.items() if not k.startswith('LOOM_')}, LOOM_STORAGE='mnesia', MIX_ENV='dev', PHX_SERVER='false',
                          LOOM_MNESIA_DIR=str(fixture / 'source'), LOOM_RESTORE_FIXTURE_ROOT=str(fixture))
        run(['mix', 'run', '--no-start', 'scripts/qualify_restore.exs', 'backup'], source_env,
            cwd=ROOT / 'examples/dashboard_host')
        backup = fixture / 'host.backup'
        if env.get('LOOM_PG_PROJECTION_TEST') == '1':
            rich = fixture / 'projection.backup'
            run(['escript', ROOT / 'scripts/fixtures/projection_backup.escript', backup, rich], env)
            backup = rich
        source_hash = hashlib.sha256(backup.read_bytes()).hexdigest()
        hosts = scratch / 'hosts.json'
        hosts.write_text(json.dumps({name: 'dashboard-fixture-v1' for name in ('dashboard_host_drafts',
            'dashboard_host_effect_receipts', 'dashboard_host_remote_submissions', 'restore_fixture_host_settings')}))
        bundle = scratch / 'bundle'
        run(['escript', ROOT / 'tools/legacy_mnesia_export/export.escript', backup, bundle, hosts], env)
        seal = (bundle / 'manifest.sha256').read_text()
        verified = verify(bundle, seal)
        env['LOOM_PG_STAGE_BUNDLE'] = str(bundle)
        env['LOOM_PG_PROJECT_BACKUP'] = str(backup)
        for db in ('loom_pg5_stage', 'loom_pg5_busy'):
            helper(dict(env, LOOM_IMPORT_DATABASE=db), 'setup')
        assert native(env, 'register', 'fixture', bundle / 'manifest.json', seal, expected=1)['error']
        checks.append('missing staging schema refuses registration')
        assert native(env, 'install')['schema_version'] == 1
        assert native(env, 'install')['schema_version'] == 1
        runtime = dict(env, LOOM_IMPORT_USERNAME='loom_runtime', LOOM_IMPORT_PASSWORD=env['LOOM_PG_TEST_RUNTIME_PASSWORD'])
        assert native(runtime, 'install', expected=1)['error']
        with ThreadPoolExecutor(max_workers=2) as pool:
            futures = [pool.submit(native, env, 'register', 'fixture', bundle / 'manifest.json', seal) for _ in range(2)]
            registrations = [future.result() for future in futures]
        assert registrations[0] == registrations[1]
        assert registrations[0]['staged_chunks'] == 0
        checks.append('concurrent registration is atomic and idempotent')
        helper(env, 'blocked-owner')
        assert native(runtime, 'status', 'fixture', expected=1)['error']
        assert native(runtime, 'chunk', 'fixture', '0', bundle / 'chunk-000000.jsonl', expected=1)['error']
        checks.append('runtime role cannot read or write archive; owners cannot start')

        helper(env, 'barrier-install')
        holder = subprocess.Popen(['escript', str(FIXTURE), 'barrier-hold'], cwd=ROOT, env=env,
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
        writer = None
        try:
            assert holder.stdout.readline().strip() == 'BARRIER HELD'
            writer = subprocess.Popen(['escript', str(NATIVE), 'chunk', 'fixture', '0', str(bundle / 'chunk-000000.jsonl')],
                                      cwd=ROOT, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
            helper(env, 'barrier-wait')
            stop(writer)
        finally:
            if writer is not None:
                stop(writer)
            stop(holder)
        helper(env, 'barrier-remove')
        helper(env, 'empty-chunks')
        assert native(env, 'status', 'fixture')['staged_chunks'] == 0
        checks.append('VM kill after first row rolls back rows and receipt together')

        first = json.loads(run([sys.executable, CLI, 'stage', bundle, '--migration-id', 'fixture',
                               '--expected-sha256', seal, '--stop-after', '1'], env))
        assert first['staged_chunks'] == 1
        helper(env, 'blocked-owner')
        checks.append('explicit chunk-boundary interruption survives a fresh VM')

        with EngineProxy(int(env['LOOM_PG_TEST_PORT'])) as proxy:
            proxy.marker = b'loom-legacy-term-v1'
            proxy.armed = True
            fault_env = dict(env, LOOM_IMPORT_PORT=str(proxy.server_address[1]))
            writer = subprocess.Popen(['escript', str(NATIVE), 'chunk', 'fixture', '1', str(bundle / 'chunk-000001.jsonl')],
                                      cwd=ROOT, env=fault_env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
            try:
                deadline = time.monotonic() + 30
                while proxy.held_commit_replies != 1:
                    if writer.poll() is not None or time.monotonic() > deadline:
                        raise RuntimeError('No confirmed staging COMMIT observed')
                    time.sleep(0.02)
                proxy.release_reply.set()
                output, _ = writer.communicate(timeout=20)
                assert writer.returncode == 1 and json.loads(output)['error'] == 'commit_unknown'
            finally:
                stop(writer)
                proxy.shutdown()
        checks.append('lost confirmed COMMIT reply returns explicit unknown durability')

        resumed = json.loads(run([sys.executable, CLI, 'stage', bundle, '--migration-id', 'fixture', '--expected-sha256', seal], env))
        assert resumed['staged_chunks'] == verified['chunks'] and resumed['staged_rows'] == verified['rows']
        assert resumed['state'] == 'importing' and not resumed['activation_ready']
        helper(env, 'verify-bytes')
        helper(env, 'blocked-owner')
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(lambda _: native(env, 'chunk', 'fixture', '0', bundle / 'chunk-000000.jsonl'), range(2)))
        assert results == [resumed, resumed]
        checks.append('resume and concurrent replay preserve every byte without duplicates')

        assert native(env, 'register', 'different-id', bundle / 'manifest.json', seal, expected=1)['error'] == 'import_conflict'
        altered = json.loads((bundle / 'manifest.json').read_text())
        altered['source_sha256'] = '0' * 64
        changed = scratch / 'changed-manifest.json'
        changed.write_text(json.dumps(altered))
        changed_hash = hashlib.sha256(changed.read_bytes()).hexdigest()
        assert native(env, 'register', 'fixture', changed, changed_hash, expected=1)['error'] == 'import_conflict'
        assert native(env, 'chunk', 'fixture', '0', bundle / 'chunk-000001.jsonl', expected=1)['error'] == 'chunk_mismatch'
        assert native(env, 'status', 'fixture') == resumed
        checks.append('different migration, manifest and chunk content cannot overwrite staging')

        busy = dict(env, LOOM_IMPORT_DATABASE='loom_pg5_busy')
        native(busy, 'install')
        helper(busy, 'host-table')
        assert native(busy, 'register', 'fixture', bundle / 'manifest.json', seal, expected=1)['error'] == 'target_not_empty'
        helper(busy, 'host-preserved')
        checks.append('unrelated host tables rejected and preserved')
        helper(busy, 'busy')
        assert native(busy, 'register', 'fixture', bundle / 'manifest.json', seal, expected=1)['error'] == 'target_not_empty'
        checks.append('nonempty unrelated target rejected')
        helper(busy, 'extra-grant')
        assert native(busy, 'install', expected=1)['error'] == 'insecure_staging_schema'
        helper(busy, 'remove-grant')
        checks.append('non-owner staging grants rejected')
        helper(busy, 'alter-schema')
        assert native(busy, 'install', expected=1)['error'] == 'incompatible_staging_schema'
        checks.append('staging catalog drift rejected')
        if env.get('LOOM_PG_PROJECTION_TEST') == '1':
            from postgres_projection_fixture import qualify
            checks.extend(qualify(env, bundle, seal, scratch))
        helper(env, 'corrupt-row')
        assert native(env, 'chunk', 'fixture', '0', bundle / 'chunk-000000.jsonl', expected=1)['error'] == 'corrupt_staging'
        checks.append('receipt replay detects altered staged rows instead of repairing silently')
        assert hashlib.sha256(backup.read_bytes()).hexdigest() == source_hash
    print(json.dumps({'result': 'passed', 'checks': checks, 'source_rows': verified['rows'],
                      'source_instances': verified['instances'],
                      'lost_commit_replies': 2 if env.get('LOOM_PG_PROJECTION_TEST') == '1' else 1,
                      'killed_importer_vms': 2 if env.get('LOOM_PG_PROJECTION_TEST') == '1' else 1,
                      'activation_ready': False}), flush=True)


if __name__ == '__main__':
    main()
