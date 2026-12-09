#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""PG-1 real database qualification. Creates/removes only its unique Compose project.
Never connects to the live dashboard, migrates Mnesia, or calls a model provider.
"""
import argparse
import json
import os
from pathlib import Path
import secrets
import signal
import re
import socket
import subprocess
import time
import tempfile

ROOT = Path(__file__).resolve().parents[1]
COMPOSE = ROOT / 'examples/postgres/compose.yaml'
IMAGE = 'postgres:18.6@sha256:86c951e05bf56c93d95d397747fb8820ac76cc3bedb78f43abd83eedbe3666ae'


def main(store=False, engine=False, effects=False, outbox=False, remote=False, dashboard=False, embedded=False, staging=False, projection=False, semantic=False, migration=False, code=False):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True, help='New evidence directory')
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    output = args.output.resolve()
    project = ('loom-pg6-' if code else 'loom-pg5-' if staging or projection or semantic or migration else 'loom-pg4-' if effects or remote or dashboard or embedded else 'loom-pg3-' if engine else 'loom-pg2-' if store else 'loom-pg1-') + secrets.token_hex(6)
    with socket.socket() as listener:
        listener.bind(('127.0.0.1', 0))
        port = listener.getsockname()[1]
    admin, runtime = secrets.token_hex(24), secrets.token_hex(24)
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(('LOOM_PG_', 'LOOM_IMPORT_')) and k not in {'DEBUG', 'REBAR_PROFILE', 'ERL_LIBS'}}
    tls = tempfile.TemporaryDirectory(prefix='loom-pg1-tls-')
    certs = Path(tls.name)
    env.update(LOOM_PG_PORT=str(port), LOOM_PG_MIGRATOR_PASSWORD=admin,
               LOOM_PG_RUNTIME_PASSWORD=runtime, LOOM_PG_TEST_PORT=str(port),
               LOOM_PG_TEST_MIGRATOR_PASSWORD=admin, LOOM_PG_TEST_RUNTIME_PASSWORD=runtime)
    compose = ['docker', 'compose', '-p', project, '-f', str(COMPOSE)]
    report = {'phase': 'PG-6.1 coding' if code else 'PG-5 migration rehearsal' if migration else 'PG-5 engine preflight' if semantic else 'PG-5 native projection' if projection else 'PG-5 archive staging' if staging else 'PG-4 embedded host' if embedded else 'PG-4 dashboard host' if dashboard else 'PG-4 remote host' if remote else 'PG-4 outbox' if outbox else 'PG-4 effects' if effects else 'PG-3 integration' if engine else 'PG-2' if store else 'PG-1', 'result': 'running', 'image': IMAGE, 'steps': [],
              'revision': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()}
    from check_d3_release import source_digest
    report['source_sha256'] = source_digest()

    def write():
        (output / 'report.json').write_text(json.dumps(report, indent=2) + '\n')

    def run(name, command, timeout=180, cwd=ROOT, complete=None):
        print('START', name, flush=True)
        started = time.monotonic()
        try:
            result = subprocess.run(command, cwd=cwd, env=env, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, timeout=timeout, text=True)
            stdout, returncode = result.stdout, result.returncode
        except subprocess.TimeoutExpired as timed_out:
            # Keep what the step printed, so a timeout shows where it stopped.
            stdout = timed_out.output or ''
            stdout = (stdout.decode(errors='replace') if isinstance(stdout, bytes) else stdout) + \
                '\nTIMEOUT after %d seconds\n' % timeout
            returncode = None
        safe = stdout.replace(admin, '[REDACTED]').replace(runtime, '[REDACTED]')
        (output / (name + '.log')).write_text(safe)
        passed = returncode == 0 and (complete is None or re.search(complete, safe) is not None)
        report['steps'].append({'name': name, 'result': 'passed' if passed else 'failed',
                                'seconds': round(time.monotonic()-started, 2), 'log': name+'.log'})
        write()
        if not passed:
            raise RuntimeError(name + ' failed; see ' + str(output / (name+'.log')))
        print('PASS ', name, flush=True)

    def interrupted(signum, _frame):
        raise KeyboardInterrupt('Qualification interrupted by signal ' + str(signum))

    previous_sigterm = signal.signal(signal.SIGTERM, interrupted)
    write()
    try:
        run('database', compose + ['up', '-d', '--wait'], 180)
        run('version', compose + ['exec', '-T', 'postgres', 'postgres', '--version'])
        run('tls-ca', ['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
                       '-keyout', str(certs/'ca.key'), '-out', str(certs/'ca.crt'),
                       '-subj', '/CN=Loom PG1 CA', '-days', '1'])
        run('tls-request', ['openssl', 'req', '-newkey', 'rsa:2048', '-nodes',
                            '-keyout', str(certs/'server.key'), '-out', str(certs/'server.csr'),
                            '-subj', '/CN=localhost'])
        (certs/'extensions').write_text('subjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\n')
        run('tls-sign', ['openssl', 'x509', '-req', '-in', str(certs/'server.csr'),
                         '-CA', str(certs/'ca.crt'), '-CAkey', str(certs/'ca.key'), '-CAcreateserial',
                         '-out', str(certs/'server.crt'), '-days', '1', '-extfile', str(certs/'extensions')])
        for suffix in ('key', 'crt'):
            run('tls-copy-'+suffix, compose + ['cp', str(certs/('server.'+suffix)),
                                               'postgres:/tmp/loom-pg1-server.'+suffix])
        run('tls-install', compose + ['exec', '-T', '-u', 'root', 'postgres', 'sh', '-c',
            'install -o postgres -g postgres -m 600 /tmp/loom-pg1-server.key "$PGDATA/server.key" && '
            'install -o postgres -g postgres -m 644 /tmp/loom-pg1-server.crt "$PGDATA/server.crt" && '
            'rm /tmp/loom-pg1-server.key /tmp/loom-pg1-server.crt'])
        run('tls-enable', compose + ['exec', '-T', 'postgres', 'psql', '-U', 'loom_migrator',
            '-d', 'loom_pg1', '-v', 'ON_ERROR_STOP=1', '-c', "ALTER SYSTEM SET ssl='on'",
            '-c', 'SELECT pg_reload_conf()'])
        env['LOOM_PG_TEST_CA'] = str(certs/'ca.crt')
        run('foundation', ['rebar3', 'eunit', '--module=loom_pg_foundation_tests'], 180)
        if store:
            run('store-database', compose + ['exec', '-T', 'postgres', 'psql', '-U', 'loom_migrator',
                '-d', 'loom_pg1', '-v', 'ON_ERROR_STOP=1', '-c', 'CREATE DATABASE loom_pg2'])
            from postgres_commit_proxy import CommitProxy
            with CommitProxy(port) as proxy:
                env['LOOM_PG_COMMIT_PROXY_PORT'] = str(proxy.server_address[1])
                try:
                    run('store', ['rebar3', 'eunit', '--module=loom_store_accounting_tests,loom_pg_pending_tests,loom_pg_store_tests'], 240)
                    report['lost_commit_replies'] = proxy.lost_commit_replies
                    if proxy.lost_commit_replies != 1:
                        raise RuntimeError('Lost COMMIT acknowledgement was not observed exactly once')
                finally:
                    proxy.shutdown()
        if engine:
            run('engine-database', compose + ['exec', '-T', 'postgres', 'psql', '-U', 'loom_migrator',
                '-d', 'loom_pg1', '-v', 'ON_ERROR_STOP=1', '-c', 'CREATE DATABASE loom_pg3'])
            env['LOOM_PG_ENGINE_TEST'] = '1'
            from postgres_commit_proxy import EngineProxy
            with EngineProxy(port) as proxy:
                env['LOOM_PG_ENGINE_PROXY_PORT'] = str(proxy.server_address[1])
                env['LOOM_PG_ENGINE_CONTROL_PORT'] = str(proxy.control.server_address[1])
                try:
                    run('engine', ['rebar3', 'eunit', '--module=loom_pg_engine_tests'], 180)
                    report['held_engine_commit_replies'] = proxy.held_commit_replies
                    if proxy.held_commit_replies != 4:
                        raise RuntimeError('Expected four confirmed engine COMMIT replies to be held')
                finally:
                    proxy.shutdown()
            run('fresh-vm', ['rebar3', 'eunit', '--module=loom_pg_fresh_tests'], 180)
            run('payloads', ['rebar3', 'eunit', '--module=loom_pg_payload_tests,loom_pg_collections_tests'], 180)
            env['LOOM_PG_NATIVE_TEST'] = '1'
            env['LOOM_PG_TEST_CONTAINER'] = subprocess.check_output(compose + ['ps', '-q', 'postgres'], env=env, text=True).strip()
            env['LOOM_PG_NATIVE_REPORT'] = str(output / 'native-coverage.json')
            run('native-postgres', ['rebar3', 'eunit', '--module=loom_pg_native_tests'], 900)
            report['native_coverage'] = json.loads((output / 'native-coverage.json').read_text())
            run('sdk-postgres', ['mix', 'test'], 1800, cwd=ROOT / 'packages/loom_elixir')
        if effects:
            run('effects-database', compose + ['exec', '-T', 'postgres', 'psql', '-U', 'loom_migrator',
                '-d', 'loom_pg1', '-v', 'ON_ERROR_STOP=1', '-c', 'CREATE DATABASE loom_pg4_effects'])
            env['LOOM_PG_EFFECTS_TEST'] = '1'
            from postgres_commit_proxy import CommitProxy
            with CommitProxy(port) as proxy:
                env['LOOM_PG_COMMIT_PROXY_PORT'] = str(proxy.server_address[1])
                try:
                    run('effects', ['rebar3', 'eunit', '--module=loom_effects_pg_tests'], 180)
                    report['lost_effect_commit_replies'] = proxy.lost_commit_replies
                    if proxy.lost_commit_replies != 1:
                        raise RuntimeError('Effect COMMIT acknowledgement was not dropped exactly once')
                finally:
                    proxy.shutdown()
            run('sdk-effects', ['mix', 'test'],
                600, cwd=ROOT / 'packages/loom_elixir')
        if outbox:
            for database in ('loom_pg4_sender', 'loom_pg4_receiver', 'loom_pg4_identity_upgrade'):
                run(database, compose + ['exec', '-T', 'postgres', 'psql', '-U', 'loom_migrator',
                    '-d', 'loom_pg1', '-v', 'ON_ERROR_STOP=1', '-c', 'CREATE DATABASE ' + database])
            env['LOOM_PG_OUTBOX_TEST'] = '1'
            from postgres_commit_proxy import EngineProxy
            with EngineProxy(port) as proxy:
                env['LOOM_PG_OUTBOX_PROXY_PORT'] = str(proxy.server_address[1])
                env['LOOM_PG_OUTBOX_CONTROL_PORT'] = str(proxy.control.server_address[1])
                try:
                    run('outbox', ['rebar3', 'eunit', '--module=loom_outbox_pg_tests,loom_receiver_pg_tests'], 180)
                    report['held_outbox_commit_replies'] = proxy.held_commit_replies
                    if proxy.held_commit_replies != 5:
                        raise RuntimeError('Expected five confirmed outbox/receiver-identity COMMIT replies to be withheld')
                finally:
                    proxy.shutdown()
            run('sdk-outbox', ['mix', 'test', 'test/outbox_postgres_test.exs'],
                180, cwd=ROOT / 'packages/loom_elixir')
        if remote:
            env['LOOM_PG_REMOTE_TEST'] = '1'
            host = ROOT / 'examples/remote_host'
            for database in ('loom_pg4_remote_sender_test', 'loom_pg4_remote_receiver_test',
                             'loom_pg4_remote_sender', 'loom_pg4_remote_receiver'):
                run(database, compose + ['exec', '-T', 'postgres', 'psql', '-U', 'loom_migrator',
                    '-d', 'loom_pg1', '-v', 'ON_ERROR_STOP=1', '-c', 'CREATE DATABASE ' + database])
            run('remote-dependencies', ['mix', 'deps.get'], 120, cwd=host)
            run('remote-compile', ['mix', 'compile', '--warnings-as-errors'], 120, cwd=host)
            run('remote-migrate', ['mix', 'run', '-r', 'scripts/database.exs', '-e',
                'RemoteHost.TestDatabase.prepare()'], 120, cwd=host)
            run('remote-tests', ['mix', 'test'], 180, cwd=host)
            run('remote-recovery', ['python3', 'scripts/remote_host_recovery.py'], 240)
        if code:
            env.update(LOOM_PG_CODE_TEST='1', MIX_ENV='dev')
            env.setdefault('ERL_FLAGS', '+S 4:4')
            host = ROOT / 'packages/loom_code'
            for suffix in ('test', 'crash', 'inspection', 'release'):
                run('code-db-' + suffix, compose + ['exec', '-T', 'postgres', 'psql', '-U', 'loom_migrator',
                    '-d', 'loom_pg1', '-v', 'ON_ERROR_STOP=1', '-c', 'CREATE DATABASE loom_pg6_code_' + suffix])
            run('code-dependencies', ['mix', 'deps.get'], 120, cwd=host)
            run('code-compile', ['mix', 'compile', '--warnings-as-errors'], 180, cwd=host)
            run('code-migrate', ['mix', 'run', '--no-start', 'scripts/postgres_database.exs'], 120, cwd=host)
            run('code-tests', ['mix', 'test', '--max-cases', '2'], 600, cwd=host)
            run('code-inspection', ['python3', 'scripts/check_code_inspection.py', '--postgres',
                '--artifacts-dir', str(output / 'code-inspection')], 300)
            env['MIX_ENV'] = 'prod'
            # A fresh release tree prevents obsolete application directories from surviving.
            import shutil
            shutil.rmtree(host / '_build/prod/rel/loom_code', ignore_errors=True)
            run('code-release', ['mix', 'release', '--overwrite'], 300, cwd=host)
            with tempfile.TemporaryDirectory(prefix='loom-pg6-code-release-') as release_root:
                env['LOOM_PG_CODE_RELEASE_ROOT'] = release_root
                for phase in ('create', 'reopen'):
                    env['LOOM_PG_CODE_RELEASE_PHASE'] = phase
                    run('code-release-' + phase, ['_build/prod/rel/loom_code/bin/loom_code', 'eval',
                        'Code.eval_file("scripts/qualify_postgres_release.exs")'], 120, cwd=host,
                        complete='PostgreSQL coding release ' + phase + ' passed with Mnesia stopped')
            env['MIX_ENV'] = 'dev'
        if dashboard:
            receipt_key = certs / 'dashboard-receipt.key'
            receipt_key.write_text(secrets.token_hex(32) + '\n')
            receipt_key.chmod(0o600)
            env.update(LOOM_RECEIPT_KEY_FILE=str(receipt_key), LOOM_DEMO_SEED='false')
            env.setdefault('ERL_FLAGS', '+S 4:4')
            env.update(LOOM_PG_DASHBOARD_TEST='1', LOOM_STORAGE='postgres',
                       LOOM_PG_HOST='127.0.0.1', LOOM_PG_USERNAME='loom_runtime',
                       LOOM_PG_PASSWORD=runtime, LOOM_PG_TLS='local',
                       LOOM_PG_DATABASE='loom_pg4_dashboard_test',
                       LOOM_BUDGET_MICROUNITS='1000000', PHX_SERVER='false', MIX_ENV='dev')
            env.pop('LOOM_EVENT_HISTORY_LIMIT', None)
            host = ROOT / 'examples/dashboard_host'
            for suffix in ('test', 'retention', 'recovery', 'retry', 'scheduled_retry', 'repair', 'recurring', 'browser', 'lifecycle', 'package'):
                database = 'loom_pg4_dashboard_' + suffix
                run(database, compose + ['exec', '-T', 'postgres', 'psql', '-U', 'loom_migrator',
                    '-d', 'loom_pg1', '-v', 'ON_ERROR_STOP=1', '-c', 'CREATE DATABASE ' + database])
            run('dashboard-dependencies', ['mix', 'deps.get'], 120, cwd=host)
            run('dashboard-compile', ['mix', 'compile', '--warnings-as-errors'], 120, cwd=host)
            run('dashboard-migrate', ['mix', 'run', '--no-start', '-r', 'scripts/database.exs', '-e',
                'DashboardHost.TestDatabase.prepare()'], 120, cwd=host)
            env['LOOM_PG_TEST_CONTAINER'] = subprocess.check_output(compose + ['ps', '-q', 'postgres'], env=env, text=True).strip()
            env['LOOM_PG_DATABASE'] = 'loom_pg4_dashboard_lifecycle'
            run('dashboard-lifecycle', ['mix', 'run', '--no-start', 'scripts/qualify_postgres.exs'], 120, cwd=host)
            for suffix, script in (('recovery', 'effect_recovery'), ('retry', 'retry'),
                                   ('scheduled_retry', 'scheduled_retry'), ('repair', 'repair'), ('recurring', 'recurring_schedule')):
                env['LOOM_PG_DATABASE'] = 'loom_pg4_dashboard_' + suffix
                run('dashboard-' + suffix, ['python3', 'scripts/check_host_' + script + '.py'], 360)
            env.update(MIX_ENV='prod', LOOM_PG_DATABASE='loom_pg4_dashboard_lifecycle')
            import shutil
            shutil.rmtree(host / '_build/prod/rel/dashboard_host', ignore_errors=True)
            run('dashboard-release', ['mix', 'release', '--overwrite'], 240, cwd=host)
            run('dashboard-release-boot', ['_build/prod/rel/dashboard_host/bin/dashboard_host', 'eval',
                'Application.put_env(:dashboard_host, :seed, false); '
                '{:ok, _} = Application.ensure_all_started(:dashboard_host); '
                '{:postgres, _} = DashboardHost.Storage.backend(); '
                'false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0)); '
                ':ok = Application.stop(:dashboard_host); '
                'nil = Process.whereis(:dashboard_host_postgres); '
                'IO.puts("PostgreSQL dashboard release boot passed")'], 90, cwd=host,
                complete='PostgreSQL dashboard release boot passed')
            env['MIX_ENV'] = 'dev'
            env['LOOM_PG_DATABASE'] = 'loom_pg4_dashboard_browser'
            run('dashboard-browser', ['python3', 'scripts/dashboard_postgres_browser.py', str(output)], 420)
            env['LOOM_PG_DATABASE'] = 'loom_pg4_dashboard_package'
            run('dashboard-package', ['python3', 'scripts/check_dashboard_package.py', '--postgres'], 900,
                complete='"result": "passed"')
            env['LOOM_PG_DATABASE'] = 'loom_pg4_dashboard_test'
            env['MIX_ENV'] = 'test'
            run('dashboard-tests', ['mix', 'test'], 1200, cwd=host, complete=r'Result: \d+ passed')
            env.update(LOOM_PG_DATABASE='loom_pg4_dashboard_retention', LOOM_EVENT_HISTORY_LIMIT='2')
            run('dashboard-retention', ['mix', 'test', '--only', 'retention'], 180, cwd=host, complete=r'Result: \d+ passed')
            env.pop('LOOM_EVENT_HISTORY_LIMIT')
            env['MIX_ENV'] = 'dev'
        if embedded:
            env.update(LOOM_PG_EMBEDDED_TEST='1', LOOM_STORAGE='postgres',
                       LOOM_PG_HOST='127.0.0.1', LOOM_PG_USERNAME='loom_runtime',
                       LOOM_PG_PASSWORD=runtime, LOOM_PG_TLS='local',
                       LOOM_PG_DATABASE='loom_pg4_embedded_lifecycle', MIX_ENV='dev')
            host = ROOT / 'examples/embedded_host'
            for suffix in ('path', 'git', 'release', 'lifecycle'):
                database = 'loom_pg4_embedded_' + suffix
                run(database, compose + ['exec', '-T', 'postgres', 'psql', '-U', 'loom_migrator',
                    '-d', 'loom_pg1', '-v', 'ON_ERROR_STOP=1', '-c', 'CREATE DATABASE ' + database])
            run('embedded-dependencies', ['mix', 'deps.get'], 120, cwd=host)
            run('embedded-compile', ['mix', 'compile', '--warnings-as-errors'], 120, cwd=host)
            run('embedded-lifecycle', ['mix', 'run', '--no-start', 'scripts/qualify_postgres.exs'], 120, cwd=host,
                complete='PostgreSQL embedded schema, pool and both instance ownership checks passed')
            run('embedded-migrate', ['mix', 'run', '--no-start', '-r', 'scripts/database.exs', '-e',
                'for db <- ~w(loom_pg4_embedded_path loom_pg4_embedded_git loom_pg4_embedded_release), '
                'do: EmbeddedHost.TestDatabase.prepare(db)'], 120, cwd=host)
            run('embedded-package', ['python3', 'scripts/check_embedded_package.py', '--postgres'], 900,
                complete='"result": "passed"')
        if staging or projection or semantic or migration:
            env['LOOM_PG_PROJECTION_TEST'] = '1' if projection else '0'
            env.update(LOOM_PG_STAGING_TEST='1', LOOM_IMPORT_HOST='127.0.0.1',
                       LOOM_IMPORT_PORT=str(port), LOOM_IMPORT_DATABASE='loom_pg5_stage',
                       LOOM_IMPORT_USERNAME='loom_migrator', LOOM_IMPORT_PASSWORD=admin,
                       LOOM_IMPORT_TLS='local')
            databases = ['loom_pg5_migration', 'loom_pg5_migration_bad'] if migration else ['loom_pg5_semantic', 'loom_pg5_semantic_bad'] if semantic else ['loom_pg5_stage', 'loom_pg5_busy']
            if projection:
                databases += ['loom_pg5_orphan', 'loom_pg5_unknown', 'loom_pg5_oversize']
            for database in databases:
                run(database, compose + ['exec', '-T', 'postgres', 'psql', '-U', 'loom_migrator',
                    '-d', 'loom_pg1', '-v', 'ON_ERROR_STOP=1', '-c', 'CREATE DATABASE ' + database])
            run('staging-build', ['rebar3', 'compile'], 180)
            if projection:
                run('projection-codec', ['escript', 'scripts/fixtures/projection_codec.escript', str(ROOT)], 30)
            run('migration-rehearsal' if migration else 'semantic-preflight' if semantic else 'projection-recovery' if projection else 'staging-recovery',
                ['python3', 'scripts/postgres_migration_fixture.py' if migration else 'scripts/postgres_semantic_fixture.py' if semantic else 'scripts/postgres_staging_fixture.py'], 900,
                complete='"result": "passed"')
        if source_digest() != report['source_sha256']:
            raise RuntimeError('Candidate source changed during qualification')
        report['result'] = 'passed'
    except BaseException as exc:
        report.update(result='failed', error=str(exc).replace(admin,'[REDACTED]').replace(runtime,'[REDACTED]'))
        raise
    finally:
        try:
            run('cleanup', compose + ['down', '--volumes', '--remove-orphans'], 60)
        except Exception:
            report['result'] = 'failed'
            raise
        finally:
            tls.cleanup()
            write()
            signal.signal(signal.SIGTERM, previous_sigterm)
    print(report['phase'] + ' qualification passed:', output / 'report.json')


if __name__ == '__main__':
    main()
