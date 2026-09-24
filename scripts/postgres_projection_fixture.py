"""Projection checkpoint qualification, inside the disposable staging fixture."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
import subprocess
import sys
import time

from postgres_commit_proxy import EngineProxy
from postgres_staging_fixture import CLI, FIXTURE, NATIVE, ROOT, helper, native, run, stop


def qualify(env, bundle, seal, scratch):
    checks = []
    assert native(env, 'project', 'fixture', seal, 'projects', '0', expected=1)['error']
    assert native(env, 'install-projection')['projection_version'] == 1
    assert native(env, 'install-projection')['projection_version'] == 1
    runtime = dict(env, LOOM_IMPORT_USERNAME='loom_runtime', LOOM_IMPORT_PASSWORD=env['LOOM_PG_TEST_RUNTIME_PASSWORD'])
    assert native(runtime, 'project', 'fixture', seal, 'projects', '0', expected=1)['error']
    assert native(env, 'project', 'fixture', seal, 'tasks', '0', expected=1)['error'] == 'incomplete_projection'
    assert native(env, 'project', 'fixture', '0' * 64, 'projects', '0', expected=1)['error'] == 'manifest_mismatch'
    helper(env, 'empty-projection')
    checks.append('explicit extension, trusted manifest, runtime denial and dependency order enforced')

    helper(env, 'projection-barrier-install')
    holder = subprocess.Popen(['escript', str(FIXTURE), 'barrier-hold'], cwd=ROOT, env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
    writer = None
    try:
        assert holder.stdout.readline().strip() == 'BARRIER HELD'
        writer = subprocess.Popen(['escript', str(NATIVE), 'project', 'fixture', seal, 'projects', '0'],
                                  cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
        try:
            helper(env, 'projection-barrier-wait')
        except Exception:
            if writer.poll() is not None:
                print(writer.stdout.read(), flush=True)
            raise
        stop(writer)
    finally:
        if writer is not None:
            stop(writer)
        stop(holder)
    helper(env, 'projection-barrier-remove')
    helper(env, 'empty-projection')
    checks.append('killed projection VM rolls native parents, collection children and receipt back together')

    with EngineProxy(int(env['LOOM_PG_TEST_PORT'])) as proxy:
        proxy.marker = b'projects'
        proxy.armed = True
        fault = dict(env, LOOM_IMPORT_PORT=str(proxy.server_address[1]))
        writer = subprocess.Popen(['escript', str(NATIVE), 'project', 'fixture', seal, 'projects', '0'],
                                  cwd=ROOT, env=fault, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
        try:
            deadline = time.monotonic() + 30
            while proxy.held_commit_replies != 1:
                if writer.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError('No confirmed projection COMMIT observed')
                time.sleep(0.02)
            proxy.release_reply.set()
            output, _ = writer.communicate(timeout=20)
            assert writer.returncode == 1 and json.loads(output)['error'] == 'commit_unknown'
        finally:
            stop(writer)
            proxy.shutdown()
    checks.append('lost projection COMMIT reply is explicit and resumable')

    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(lambda _: native(env, 'project', 'fixture', seal, 'projects', '0'), range(2)))
    assert results[0] == results[1] and not results[0]['projection_complete']
    command = [sys.executable, CLI, 'project', bundle, '--migration-id', 'fixture', '--expected-sha256', seal]
    partial = json.loads(run([*command, '--stop-after', '1'], env))
    assert not partial['projection_complete'] and not partial['activation_ready']
    complete = json.loads(run(command, env))
    assert complete['projection_complete'] and not complete['activation_ready']
    assert complete['host_migrations_required'] == 4 and complete['semantic_validation'] == 'pending'
    assert len(complete['phases']) == 13
    assert json.loads(run(command, env)) == complete
    helper(env, 'verify-projection')
    helper(env, 'projected-owner-blocked')
    checks.append('fresh-VM resume and concurrent replay retain exact source values across all 12 logical tables')
    checks.append('large histories and attempt fields, receipt bytes, counter values and derived indexes preserved')
    checks.append('paused schedules and uncertain reservations preserved; owners and activation remain blocked')

    helper(env, 'corrupt-native')
    assert 'corrupt_projection' in run(command, env, expected=1)
    helper(env, 'restore-native')
    helper(env, 'extra-child')
    assert 'corrupt_projection' in run(command, env, expected=1)
    helper(env, 'remove-child')
    assert json.loads(run(command, env)) == complete
    checks.append('replay detects altered indexed columns and extra collection children without repair')
    for mode, code in [('orphan', 'invalid_reference'), ('unknown', 'unsupported_archive_atom'),
                       ('oversize', 'unsupported_native_value')]:
        rejected_env = dict(env, LOOM_IMPORT_DATABASE='loom_pg5_' + mode)
        helper(rejected_env, 'setup')
        transformed = scratch / (mode + '.backup')
        rejected_bundle = scratch / (mode + '-bundle')
        run(['escript', ROOT / 'scripts/fixtures/projection_backup.escript', mode,
             env['LOOM_PG_PROJECT_BACKUP'], transformed], env)
        run(['escript', ROOT / 'tools/legacy_mnesia_export/export.escript', transformed,
             rejected_bundle, scratch / 'hosts.json'], env)
        rejected_seal = (rejected_bundle / 'manifest.sha256').read_text()
        native(rejected_env, 'install')
        run([sys.executable, CLI, 'stage', rejected_bundle, '--migration-id', 'fixture',
             '--expected-sha256', rejected_seal], rejected_env)
        native(rejected_env, 'install-projection')
        rejected_command = [sys.executable, CLI, 'project', rejected_bundle, '--migration-id', 'fixture',
                            '--expected-sha256', rejected_seal]
        assert code in run(rejected_command, rejected_env, expected=1)
        helper(rejected_env, 'rejected-projection')
        assert not native(rejected_env, 'projection-status', 'fixture')['projection_complete']
        checks.append(mode + ' source rejected before unsafe projection or activation')
    checks.append('bounded codec rejects new atoms, duplicate keys and excessive nesting')
    return checks
