"""Offline dashboard migration, frozen verification, activation and abort rehearsal."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import sys
import subprocess
import time
import tempfile

from postgres_staging_fixture import ROOT, CLI, FIXTURE, NATIVE, helper, native, run, stop
from postgres_commit_proxy import EngineProxy


def main():
    assert os.environ.get('LOOM_PG_STAGING_TEST') == '1'
    env = dict(os.environ, LOOM_IMPORT_DATABASE='loom_pg5_migration')
    checks = []
    with tempfile.TemporaryDirectory(prefix='loom-migration-') as scratch:
        scratch = Path(scratch)
        source = scratch / 'source'
        source.mkdir()
        (source / '.restore-fixture').write_text('disposable restore qualification\n')
        source_env = dict({k: v for k, v in env.items() if not k.startswith('LOOM_')},
                          MIX_ENV='dev', PHX_SERVER='false', LOOM_STORAGE='mnesia',
                          LOOM_PG_MIGRATION_TEST='1', LOOM_MNESIA_DIR=str(source / 'source'), LOOM_RESTORE_FIXTURE_ROOT=str(source))
        run(['mix', 'run', '--no-start', 'scripts/qualify_restore.exs', 'backup'], source_env,
            cwd=ROOT / 'examples/dashboard_host')
        backup = source / 'host.backup'
        original = hashlib.sha256(backup.read_bytes()).hexdigest()
        hosts = scratch / 'hosts.json'
        hosts.write_text(json.dumps({name: 'dashboard-v1' for name in (
            'dashboard_host_drafts', 'dashboard_host_effect_receipts',
            'dashboard_host_remote_submissions', 'restore_fixture_host_settings')}))
        bundle = scratch / 'bundle'
        run(['escript', ROOT / 'tools/legacy_mnesia_export/export.escript', backup, bundle, hosts], env)
        seal = (bundle / 'manifest.sha256').read_text()
        authority = scratch / 'authority.json'
        ah = run(['escript', ROOT / 'scripts/fixtures/migration_authority.escript', backup, bundle, authority], env).strip()

        def cmd(verb, expected=0, auth=authority, digest=ah, target=env):
            args = [sys.executable, CLI, verb, bundle, '--migration-id', 'fixture', '--expected-sha256', seal]
            if verb in ('host', 'verify-final', 'activate', 'abort'):
                args += ['--authority', auth, '--authority-sha256', digest]
            output = run(args, target, expected)
            return json.loads(output) if expected == 0 else output

        helper(env, 'setup')
        native(env, 'install')
        cmd('stage')
        native(env, 'install-projection')
        cmd('project')
        cmd('verify')
        native(env, 'install-completion')
        assert 'incomplete_host_migration' in cmd('verify-final', 1)
        cmd('host')
        cmd('host')
        before = helper(env, 'migration-fingerprint')
        result = cmd('verify-final')
        assert result['activation_ready'] and result['host_authority'] == 'passed'
        assert result['public_view_comparison'] == 'passed'
        assert before == helper(env, 'migration-fingerprint')
        checks.append('host migration replays and full final verification is read-only')
        print('PASS final read-only verification', flush=True)
        for key, value, error in [('contexts', [], 'host_authority_denied'),
                                   ('expires_at_unix_ms', 0, 'host_authority_expired'),
                                   ('policy_sha256', '0'*64, 'host_policy_mismatch'),
                                   ('receipt_key_sha256', '0'*64, 'host_authority_mismatch'),
                                   ('external_state', ['unresolved'], 'unresolved_host_state'),
                                   ('source_writers_stopped', False, 'cutover_not_quiescent')]:
            a = json.loads(authority.read_text())
            a[key] = value
            bad = scratch / (key+'.json')
            bad.write_text(json.dumps(a))
            digest = hashlib.sha256(bad.read_bytes()).hexdigest()
            assert error in cmd('activate', 1, bad, digest)
            assert before == helper(env, 'migration-fingerprint')
            checks.append('activation rejects '+key+' without writes')
        runtime = dict(env, LOOM_IMPORT_USERNAME='loom_runtime', LOOM_IMPORT_PASSWORD=env['LOOM_PG_TEST_RUNTIME_PASSWORD'])
        assert cmd('activate', 1, target=runtime)
        helper(env, 'migration-runtime-denied')
        assert before == helper(env, 'migration-fingerprint')
        checks.append('runtime role cannot activate or read private migration data')
        for kind, error in [('host', 'host_projection_conflict'), ('native', 'corrupt_projection')]:
            helper(env, 'migration-corrupt-'+kind)
            changed = helper(env, 'migration-fingerprint')
            assert error in cmd('activate', 1)
            assert changed == helper(env, 'migration-fingerprint')
            helper(env, 'migration-restore-'+kind)
            assert before == helper(env, 'migration-fingerprint')
            checks.append('activation rechecks '+kind+' changes after passing preflight')
        helper(env, 'migration-schema-drift')
        assert 'incompatible_completion_schema' in cmd('activate', 1)
        helper(env, 'migration-schema-restore')
        checks.append('host schema drift blocks activation')
        helper(env, 'migration-barrier-install')
        holder = subprocess.Popen(['escript', str(FIXTURE), 'barrier-hold'], cwd=ROOT, env=env,
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
        writer = None
        try:
            assert holder.stdout.readline().strip() == 'BARRIER HELD'
            writer = subprocess.Popen(['escript', str(NATIVE), 'activate', 'fixture', seal, str(authority), ah],
                                      cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
            helper(env, 'migration-barrier-wait')
            stop(writer)
        finally:
            if writer is not None:
                stop(writer)
            stop(holder)
        helper(env, 'migration-barrier-remove')
        assert before == helper(env, 'migration-fingerprint')
        checks.append('killed activation VM leaves every instance importing and no activation receipt')
        with EngineProxy(int(env['LOOM_PG_TEST_PORT'])) as proxy:
            proxy.marker = seal.encode()
            proxy.armed = True
            fault = dict(env, LOOM_IMPORT_PORT=str(proxy.server_address[1]))
            writer = subprocess.Popen(['escript', str(NATIVE), 'activate', 'fixture', seal, str(authority), ah],
                                      cwd=ROOT, env=fault, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
            try:
                deadline = time.monotonic()+60
                while proxy.held_commit_replies != 1:
                    if writer.poll() is not None or time.monotonic() > deadline:
                        raise RuntimeError('No confirmed activation COMMIT observed')
                    time.sleep(0.02)
                helper(env, 'migration-activated')
                proxy.release_reply.set()
                output, _ = writer.communicate(timeout=20)
                assert writer.returncode == 1 and json.loads(output)['error'] == 'commit_unknown'
            finally:
                stop(writer)
                proxy.shutdown()
        checks.append('lost confirmed activation COMMIT is resolved through its immutable receipt')
        with ThreadPoolExecutor(max_workers=2) as pool:
            replies = list(pool.map(lambda _: cmd('activate'), range(2)))
        assert replies[0] == replies[1] and replies[0]['state'] == 'activated'
        assert native(env, 'completion-status', 'fixture', seal) == replies[0]
        helper(env, 'migration-activated')
        checks.append('concurrent activation replay preserves one immutable receipt')
        cmd('abort')
        helper(env, 'projected-owner-blocked')
        assert cmd('verify-final')['activation_ready']
        checks.append('pre-execution abort returns target to importing with owners blocked')
        # Restore only an isolated source clone, before any target owner starts.
        rollback_env = dict(source_env, LOOM_MNESIA_DIR=str(source / 'restored'))
        run(['mix', 'run', '--no-start', 'scripts/qualify_restore.exs', 'restore'], rollback_env,
            cwd=ROOT / 'examples/dashboard_host')
        checks.append('isolated source restore retains receipts and supports explicit recovery after abort')
        with ThreadPoolExecutor(max_workers=2) as pool:
            activation = list(pool.map(lambda _: cmd('activate'), range(2)))
        assert activation[0] == activation[1]
        helper(env, 'migration-activated')
        checks.append('concurrent first activation readies all instances in one commit')
        target_env = dict(env, MIX_ENV='dev', PHX_SERVER='false', LOOM_STORAGE='postgres',
                          LOOM_PG_HOST='127.0.0.1', LOOM_PG_PORT=env['LOOM_PG_TEST_PORT'],
                          LOOM_PG_DATABASE='loom_pg5_migration', LOOM_PG_USERNAME='loom_runtime',
                          LOOM_PG_PASSWORD=env['LOOM_PG_TEST_RUNTIME_PASSWORD'], LOOM_PG_TLS='local',
                          LOOM_RESTORE_FIXTURE_ROOT=str(source))
        helper(env, 'migration-break-key')
        run(['mix', 'run', '--no-start', '-e',
             'Application.put_env(:dashboard_host, :seed, false); '
             '{:error, _} = Application.ensure_all_started(:dashboard_host); '
             'nil = Process.whereis(DashboardHost.Loom); '
             'IO.puts("Missing imported key blocks host startup")'], target_env,
            cwd=ROOT / 'examples/dashboard_host')
        helper(env, 'migration-activated')
        helper(dict(env, LOOM_PG_MIGRATION_KEY=str(scratch / 'receipt.key')), 'migration-restore-key')
        checks.append('missing imported authority blocks startup before acquiring an owner')
        for _ in range(2):
            run(['mix', 'run', '--no-start', 'scripts/qualify_migration.exs'], target_env,
                cwd=ROOT / 'examples/dashboard_host')
        checks.append('two fresh host VMs preserve authority, replay, reports, artifacts and paused schedules without dispatch')
        assert 'rollback_boundary_crossed' in cmd('abort', 1)
        checks.append('abort is refused after ownership starts; no reverse migration')
        for mode, expected in [('signature', 'invalid_host_signature'), ('schedule', 'schedules_not_paused')]:
            bad_backup = scratch / (mode+'.backup')
            bad_bundle = scratch / mode
            run(['escript', ROOT / 'scripts/fixtures/migration_corruption.escript', mode, backup, bad_backup], env)
            run(['escript', ROOT / 'tools/legacy_mnesia_export/export.escript', bad_backup, bad_bundle, hosts], env)
            bad_seal = (bad_bundle / 'manifest.sha256').read_text()
            bad_authority = scratch / (mode+'-authority.json')
            bad_ah = run(['escript', ROOT / 'scripts/fixtures/migration_authority.escript', bad_backup, bad_bundle, bad_authority], env).strip()
            bad_env = dict(env, LOOM_IMPORT_DATABASE='loom_pg5_migration_bad')
            helper(bad_env, 'migration-reset')
            native(bad_env, 'install')
            args = [bad_bundle, '--migration-id', 'fixture', '--expected-sha256', bad_seal]
            run([sys.executable, CLI, 'stage', *args], bad_env)
            native(bad_env, 'install-projection')
            run([sys.executable, CLI, 'project', *args], bad_env)
            run([sys.executable, CLI, 'verify', *args], bad_env)
            native(bad_env, 'install-completion')
            args += ['--authority', bad_authority, '--authority-sha256', bad_ah]
            run([sys.executable, CLI, 'host', *args], bad_env)
            fingerprint = helper(bad_env, 'migration-fingerprint')
            assert expected in run([sys.executable, CLI, 'activate', *args], bad_env, 1)
            assert fingerprint == helper(bad_env, 'migration-fingerprint')
            checks.append('checksum-valid '+mode+' source projects but cannot activate')
            print('PASS rejected source', mode, flush=True)
        assert hashlib.sha256(backup.read_bytes()).hexdigest() == original
        checks.append('source backup unchanged throughout migration and abort')
    print(json.dumps(dict(result='passed', checks=checks, source_rows=result['source_rows'],
                          source_instances=result['instances'], public_views=result['public_views'],
                          killed_activation_vms=1, lost_commit_replies=1)), flush=True)


if __name__ == '__main__':
    main()
