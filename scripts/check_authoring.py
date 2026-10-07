#!/usr/bin/env python3
"""AF1 deterministic development acceptance, entirely inside Loom.

Creates fresh consumer examples and an isolated Compose project. Keeps all reports
and failures. Removes only its own containers/volume and ephemeral credentials.
Requires prebuilt loom-af1-host and loom-af1-worker images (see docs/authoring.md).
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import subprocess
import sys
import time
import urllib.request

import compose as local

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    def fingerprint():
        files = subprocess.check_output(['git', 'ls-files', '--cached', '--others', '--exclude-standard'], cwd=ROOT, text=True).splitlines()
        sources = sorted(set(p for p in files if p.startswith(('apps/', 'packages/', 'examples/', 'scripts/', 'docker/')) or p in ['compose.yaml', '.dockerignore', 'docs/internal/design/authoring-v1.md']))
        digest = hashlib.sha256()
        for name in sources:
            path = ROOT / name
            if path.is_file():
                digest.update(name.encode() + b'\0' + path.read_bytes())
        return digest.hexdigest()
    initial_fingerprint = fingerprint()
    project = 'loom-af1-' + secrets.token_hex(5)
    state = output / 'state'
    local.STATE = state
    local.initialize()
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(('LOOM_', 'COMPOSE_', 'RELEASE_')) and
           key not in {'MIX_ENV', 'MIX_BUILD_PATH', 'MIX_DEPS_PATH', 'MIX_EXS', 'ERL_LIBS', 'DEBUG'}}
    env['LOOM_TOKEN_FILE'] = str(state / 'app.token')
    report = {'profile': 'af1-development-v1', 'kind': 'deterministic',
              'model_evaluation': {'status': 'unsupported', 'reason': 'No instrumented independent agent-client benchmark configured'},
              'revision': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip(),
              'source_sha256': initial_fingerprint,
              'toolchain': subprocess.check_output(['elixir', '--version'], text=True),
              'python': sys.version,
              'images': {name: subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', name], text=True).strip() for name in ['loom-af1-host', 'loom-af1-worker']},
              'steps': [], 'result': 'running', 'cleanup': 'pending'}
    def write():
        (output / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    def call(name, command, timeout=30, parse=False, expected=0):
        before = time.monotonic()
        proc = subprocess.run(command, cwd=ROOT, env=env, capture_output=True, text=True, timeout=timeout)
        (output / (name + '.stdout')).write_text(proc.stdout)
        (output / (name + '.stderr')).write_text(proc.stderr)
        step = {'name': name, 'returncode': proc.returncode, 'expected': expected,
                'seconds': round(time.monotonic()-before, 3), 'passed': proc.returncode == expected}
        report['steps'].append(step)
        write()
        assert step['passed'], f'{name}: unexpected exit {proc.returncode}'
        return json.loads(proc.stdout) if parse else proc.stdout
    def dev(name, *args, expected=0):
        return call(name, [sys.executable, 'scripts/loom_dev.py', *map(str, args)], parse=True, expected=expected)
    def free_port():
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            return sock.getsockname()[1]
    config = json.loads(subprocess.check_output(local.compose('--profile', 'setup', 'config', '--format', 'json'), cwd=ROOT, text=True))
    config['name'] = project
    config['volumes']['postgres']['name'] = project + '_postgres'
    for name, service in config['services'].items():
        service.pop('build', None)
        if name in ['loom', 'migrate']:
            service['image'] = 'loom-af1-host'
        if name == 'worker':
            service['image'] = 'loom-af1-worker'
        for volume in service.get('volumes', []):
            if volume['type'] == 'bind':
                source = Path(volume['source'])
                if str(ROOT / '.local/compose') in str(source):
                    volume['source'] = str(state / source.relative_to(ROOT / '.local/compose'))
        for port in service.get('ports', []):
            port['published'] = str(free_port())
            if port['target'] == 4117:
                env['LOOM_URL'] = 'http://127.0.0.1:' + port['published']
    config_path = output / 'compose.json'
    config_path.write_text(json.dumps(config, indent=2) + '\n')
    compose = ['docker', 'compose', '-p', project, '-f', str(config_path)]
    before = time.monotonic()
    write()
    try:
        for name, package, command in [
            ('sdk-contracts', 'packages/loom_elixir', ['mix', 'test', 'test/authoring_test.exs']),
            ('http-recovery-contracts', 'packages/loom_server', ['mix', 'test', 'test/authoring_test.exs', 'test/contract_test.exs', 'test/fleet_test.exs']),
            ('cli-contracts', 'packages/loom_authoring', ['mix', 'test']),
            ('independent-worker-contracts', 'examples/sample_worker', ['mix', 'test', '--no-start'])]:
            # Separate builds and logs; do not run concurrent native compilations.
            before_test = time.monotonic()
            proc = subprocess.run(command, cwd=ROOT/package, env=env, capture_output=True, text=True, timeout=90)
            (output/(name+'.stdout')).write_text(proc.stdout)
            (output/(name+'.stderr')).write_text(proc.stderr)
            report['steps'].append({'name': name, 'returncode': proc.returncode, 'expected': 0,
                                   'seconds': round(time.monotonic()-before_test, 3), 'passed': proc.returncode == 0})
            write()
            assert proc.returncode == 0, name+' failed'
        call('schema-conformance', [sys.executable, 'scripts/check_authoring_schemas.py'])
        call('schema-freshness', [sys.executable, 'scripts/generate_service_openapi.py', '--check'])
        call('architecture', [sys.executable, 'scripts/check_architecture.py'])
        for profile in ['coding', 'document']:
            directory = output / profile
            dev(profile+'-scaffold', 'scaffold', profile, directory)
            workflow = directory / 'workflow.json'
            assert dev(profile+'-validate', 'validate', workflow)['valid']
            assert dev(profile+'-fixture', 'test', workflow)['valid']
            dev(profile+'-registration', 'register', workflow, state / 'authoring')
        workflow = output / 'coding/workflow.json'
        original = workflow.read_text()
        bad = json.loads(original)
        bad['steps'][1]['dependencies'] = ['missing']
        workflow.write_text(json.dumps(bad))
        diagnostic = dev('invalid-dependency', 'validate', workflow, expected=1)
        assert diagnostic['diagnostics'][0]['path'] == '/steps/1/dependencies/0'
        workflow.write_text(original)
        assert dev('dependency-repair', 'validate', workflow)['valid']
        bad = json.loads(original)
        bad['steps'][0]['input']['source'] = 'broken candidate'
        workflow.write_text(json.dumps(bad))
        failure = dev('failed-check', 'test', workflow, expected=1)
        assert not failure['valid'] and any(d['path'] == '/steps/1' for d in failure['diagnostics'])
        workflow.write_text(original)
        assert dev('candidate-repair', 'test', workflow)['valid']
        for case, change, code in [
                ('unsupported', lambda d: d['steps'][0].update(kind='loop'), 'unsupported_feature'),
                ('unavailable', lambda d: d['steps'][0].update(operation='private.missing'), 'operation_unavailable'),
                ('version', lambda d: d['steps'][0].update(operation_version='99'), 'incompatible_operation_version'),
                ('input', lambda d: d['steps'][0].update(input={'source': 5}), 'input_mismatch')]:
            bad = json.loads(original)
            change(bad)
            workflow.write_text(json.dumps(bad))
            assert dev(case, 'validate', workflow, expected=1)['diagnostics'][0]['code'] == code
        workflow.write_text(original)
        call('database', compose+['up', '-d', '--wait', 'postgres'], timeout=90)
        call('migrations', compose+['run', '--rm', 'migrate'], timeout=90)
        call('host-worker', compose+['up', '-d', '--wait', 'loom', 'worker'], timeout=90)
        started = time.monotonic()
        assert dev('discovery', 'discover', '--remote')['entries']
        runs = {}
        for profile in ['coding', 'document']:
            workflow = output / profile / 'workflow.json'
            assert dev(profile+'-remote-validation', 'validate', workflow, '--remote')['valid']
            command = ['run', workflow, '--command-id', 'af1-'+profile, '--host-run-id', 'af1-'+profile]
            run = dev(profile+'-run', *command)
            repeated = dev(profile+'-replay', *command)
            assert run['workflow_id'] == repeated['workflow_id']
            runs[profile] = run['workflow_id']
        token = (state/'app.token').read_text().strip()
        def get(run):
            request = urllib.request.Request(env['LOOM_URL']+'/v1/runs/'+run, headers={'Authorization': 'Bearer '+token})
            with urllib.request.urlopen(request, timeout=10) as response:
                return json.load(response)
        def await_status(run, expected):
            deadline = time.monotonic()+45
            while time.monotonic() < deadline:
                snapshot = get(run)
                if snapshot['status'] == expected:
                    return snapshot
                assert snapshot['status'] not in ['failed', 'suspended', 'cancelled'], snapshot['status']
                time.sleep(.2)
            raise RuntimeError('run did not reach '+expected)
        await_status(runs['coding'], 'completed')
        waiting = await_status(runs['document'], 'waiting_for_approval')
        publish = next(s for s in waiting['steps'] if s['id']=='publish')
        assert publish['attempts'] == []
        # The test host owns its approval policy and signs the exact native command.
        # This is an explicit fixture decision, not a fabricated client receipt.
        run = runs['document']
        assert re.fullmatch(r'[A-Za-z0-9_-]+', run)
        expression = ('c = DashboardHost.Demo.context(); '
            f'{{:ok, s}} = Loom.get(DashboardHost.Loom, c, "{run}"); '
            '{:ok, d} = Loom.Workflow.decision(s, "approve", "af1-approve", :approve, "pending"); '
            'd = %{d | receipt_ref: DashboardHost.Policy.receipt(c, d)}; '
            '{:ok, r} = Loom.decide_gate(DashboardHost.Loom, c, d); '
            '{:ok, ^r} = Loom.decide_gate(DashboardHost.Loom, c, d); :ok')
        call('trusted-approval', compose+['exec', '-T', 'loom', '/bin/sh', '/app/release.sh', 'bin/dashboard_host', 'rpc', expression])
        await_status(run, 'completed')
        receipts = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in (state/'worker/effects').glob('*.json')}
        assert len(receipts) == 6
        call('restart', compose+['restart', 'loom', 'worker'], timeout=90)
        call('restart-ready', compose+['up', '-d', '--wait', 'loom', 'worker'], timeout=90)
        for profile, run in runs.items():
            assert dev(profile+'-inspect', 'inspect', run)['status'] == 'completed'
        assert receipts == {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in (state/'worker/effects').glob('*.json')}
        seconds = round(time.monotonic()-started, 3)
        assert seconds <= 180
        assert fingerprint() == initial_fingerprint, 'Source changed during acceptance'
        report.update(result='passed', remote_journey_seconds=seconds, runs=runs,
                      receipt_count=len(receipts), receipt_reexecution=False,
                      gate_blocked_publication=True, deliberate_repairs=2,
                      cases={'E1': 'passed', 'E2': 'passed', 'E3': 'passed', 'E4': 'passed'},
                      deterministic_case_completion_rate=1.0,
                      repairs_by_case={'E1': 0, 'E2': 1, 'E3': 1, 'E4': 0},
                      fixture_policy_decisions=1, evaluator_rescues=0)
    except BaseException as error:
        report.update(result='failed', error=str(error))
    finally:
        try:
            call('cleanup', compose+['down', '--volumes', '--remove-orphans'], timeout=60)
            report['cleanup'] = 'passed'
        except BaseException as error:
            report.update(result='failed', cleanup='failed', cleanup_error=str(error))
        report['total_seconds'] = round(time.monotonic()-before, 3)
        write()
        if report['cleanup']=='passed':
            shutil.rmtree(state)
        print(json.dumps({'result': report['result'], 'report': str(output/'report.json')}))
    return 0 if report['result']=='passed' else 1

if __name__ == '__main__':
    sys.exit(main())
