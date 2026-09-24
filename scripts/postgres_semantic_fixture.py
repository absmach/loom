"""Real-backup preflight and checksum-valid semantic corruption qualification."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from postgres_staging_fixture import ROOT, CLI, NATIVE, helper, native, run


def main():
    assert os.environ.get('LOOM_PG_STAGING_TEST') == '1'
    env = dict(os.environ, LOOM_IMPORT_DATABASE='loom_pg5_semantic')
    checks = []
    with tempfile.TemporaryDirectory(prefix='loom-semantics-') as scratch:
        scratch = Path(scratch)
        source = scratch / 'source'
        source.mkdir()
        (source / '.restore-fixture').write_text('disposable restore qualification\n')
        source_env = dict({k: v for k, v in env.items() if not k.startswith('LOOM_')},
                          MIX_ENV='dev', PHX_SERVER='false', LOOM_STORAGE='mnesia',
                          LOOM_MNESIA_DIR=str(source / 'source'), LOOM_RESTORE_FIXTURE_ROOT=str(source))
        run(['mix', 'run', '--no-start', 'scripts/qualify_restore.exs', 'backup'], source_env,
            cwd=ROOT / 'examples/dashboard_host')
        backup = source / 'host.backup'
        enriched = source / 'enriched.backup'
        run(['escript', ROOT / 'scripts/fixtures/semantic_backup.escript', 'extras', backup, enriched], env)
        backup = enriched
        original_hash = hashlib.sha256(backup.read_bytes()).hexdigest()
        hosts = scratch / 'hosts.json'
        hosts.write_text(json.dumps({name: 'dashboard-fixture-v1' for name in (
            'dashboard_host_drafts', 'dashboard_host_effect_receipts',
            'dashboard_host_remote_submissions', 'restore_fixture_host_settings')}))

        def export(source, name):
            bundle = scratch / name
            run(['escript', ROOT / 'tools/legacy_mnesia_export/export.escript', source, bundle, hosts], env)
            return bundle, (bundle / 'manifest.sha256').read_text()

        def command(target, verb, bundle, seal, expected=0):
            return run([sys.executable, CLI, verb, bundle, '--migration-id', 'fixture',
                        '--expected-sha256', seal], target, expected)

        helper(env, 'setup')
        bundle, seal = export(backup, 'bundle')
        native(env, 'install')
        command(env, 'stage', bundle, seal)
        native(env, 'install-projection')
        assert 'incomplete_projection' in command(env, 'verify', bundle, seal, expected=1)
        command(env, 'project', bundle, seal)
        before = helper(env, 'semantic-fingerprint')
        result = json.loads(command(env, 'verify', bundle, seal))
        assert result['engine_preflight'] == 'passed' and not result['activation_ready']
        assert result['host_authority'] == 'pending' and result['host_migrations_required'] == 4
        assert result['original_import_receipts'] == 1
        checks.append('paused schedule, controls, bulk/cost/notification records and legacy provenance pass')
        checks.append('real two-instance backup passes engine identity, graph and retained evidence preflight')
        with ThreadPoolExecutor(max_workers=2) as pool:
            repeated = list(pool.map(lambda _: json.loads(command(env, 'verify', bundle, seal)), range(2)))
        assert repeated == [result, result]
        assert before == helper(env, 'semantic-fingerprint')
        helper(env, 'projected-owner-blocked')
        checks.append('concurrent fresh-VM verification changes no native or staging table bytes and starts no owners')
        runtime = dict(env, LOOM_IMPORT_USERNAME='loom_runtime', LOOM_IMPORT_PASSWORD=env['LOOM_PG_TEST_RUNTIME_PASSWORD'])
        assert native(runtime, 'verify', 'fixture', seal, '0', expected=1)['error']
        assert native(env, 'verify', 'fixture', '0' * 64, '0', expected=1)['error'] == 'manifest_mismatch'
        checks.append('incomplete projection, runtime role and wrong trusted manifest are rejected')
        print('PASS baseline engine preflight', flush=True)
        bad = dict(env, LOOM_IMPORT_DATABASE='loom_pg5_semantic_bad')
        for mode, expected in [('digest', 'semantic_digest_mismatch'), ('identity', 'identity_mismatch'),
                               ('status', 'unsupported_semantics'), ('graph', 'invalid_task_graph'),
                               ('input', 'semantic_digest_mismatch'), ('result', 'invalid_result_binding'),
                               ('receipt', 'receipt_binding_mismatch'), ('control', 'semantic_digest_mismatch'),
                               ('schedule', 'invalid_reference'), ('counter', 'invalid_counter'),
                               ('provenance', 'receipt_binding_mismatch'), ('report', 'semantic_digest_mismatch'),
                               ('retry', 'invalid_retry_certificate'), ('setting', 'invalid_reference')]:
            transformed = scratch / (mode + '.backup')
            run(['escript', ROOT / 'scripts/fixtures/semantic_backup.escript', mode, backup, transformed], env)
            invalid, bad_seal = export(transformed, mode)
            helper(bad, 'semantic-reset')
            native(bad, 'install')
            command(bad, 'stage', invalid, bad_seal)
            native(bad, 'install-projection')
            command(bad, 'project', invalid, bad_seal)
            before_bad = helper(bad, 'semantic-fingerprint')
            assert expected in command(bad, 'verify', invalid, bad_seal, expected=1)
            assert before_bad == helper(bad, 'semantic-fingerprint')
            checks.append('checksum-valid ' + mode + ' corruption rejected without target mutation')
            print('PASS semantic rejection', mode, flush=True)
        helper(env, 'corrupt-row')
        assert 'corrupt_staging' in command(env, 'verify', bundle, seal, expected=1)
        checks.append('altered staged bytes rejected by read-only preflight')
        assert hashlib.sha256(backup.read_bytes()).hexdigest() == original_hash
    print(json.dumps(dict(result='passed', checks=checks, core_records=result['core_records'],
                          source_instances=2, host_migrations_required=4, activation_ready=False)), flush=True)


if __name__ == '__main__':
    main()
