#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""AF1 deterministic development acceptance, entirely inside Loom.

Creates fresh consumer examples and an isolated Compose project. Keeps all reports
and failures. Removes only its own containers/volume and ephemeral credentials.
Requires prebuilt loom-af1-server and loom-af1-worker images (see docs/authoring.md).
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
    parser.add_argument('--batch1', action='store_true', help='Include advanced authoring, promotion and CLI/MCP contracts')
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    def fingerprint():
        files = subprocess.check_output(['git', 'ls-files', '--cached', '--others', '--exclude-standard'], cwd=ROOT, text=True).splitlines()
        sources = sorted(set(p for p in files if p.startswith(('apps/', 'packages/', 'examples/', 'scripts/', 'docker/')) or p in ['compose.yaml', '.dockerignore', 'docs/archive/design/authoring-v1.md']))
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
    report = {'profile': 'batch1-authoring-v1' if args.batch1 else 'af1-development-v1', 'kind': 'deterministic',
              'model_evaluation': {'status': 'unsupported', 'reason': 'Independent-client runner prepared; paid-trial authorization and frozen fixture/judge configuration pending'},
              'revision': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip(),
              'source_sha256': initial_fingerprint,
              'toolchain': subprocess.check_output(['elixir', '--version'], text=True),
              'python': sys.version,
              'images': {name: subprocess.check_output(['docker', 'image', 'inspect', '--format', '{{.Id}}', name], text=True).strip() for name in ['loom-af1-server', 'loom-af1-worker']},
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
    config = json.loads(subprocess.check_output(local.compose('--profile', 'setup', 'config', '--no-env-resolution', '--format', 'json'), cwd=ROOT, text=True))
    config['name'] = project
    config['volumes']['postgres']['name'] = project + '_postgres'
    for name, service in config['services'].items():
        service.pop('build', None)
        service.pop('env_file', None)
        if name in ['loom', 'migrate']:
            service['image'] = 'loom-af1-server'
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
            ('http-recovery-contracts', 'packages/loom_server', ['mix', 'test', 'test/authoring_test.exs', 'test/contract_test.exs', 'test/fleet_test.exs', 'test/loop_test.exs']),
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
        if args.batch1:
            call('model-runner-contracts', [sys.executable, '-m', 'unittest', 'discover', '-s', 'scripts', '-p', 'test_authoring_evaluation.py'])
            call('cli-mcp-contracts', [sys.executable, '-m', 'unittest', 'discover', '-s', 'scripts', '-p', 'test_loom_tools.py'])
        call('schema-conformance', [sys.executable, 'scripts/check_authoring_schemas.py'])
        call('schema-freshness', [sys.executable, 'scripts/generate_service_openapi.py', '--check'])
        call('architecture', [sys.executable, 'scripts/check_architecture.py'])
        for profile in (['coding', 'document', 'agentic'] if args.batch1 else ['coding', 'document']):
            directory = output / profile
            dev(profile+'-scaffold', 'scaffold', profile, directory)
            workflow = directory / 'workflow.json'
            assert dev(profile+'-validate', 'validate', workflow)['valid']
            assert dev(profile+'-fixture', 'test', workflow)['valid']
            dev(profile+'-registration', 'register', workflow, state / 'workflows')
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
                ('unsupported', lambda d: d['steps'][0].update(kind='unknown'), 'unsupported_feature'),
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
        for profile in (['coding', 'document', 'agentic'] if args.batch1 else ['coding', 'document']):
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
        if args.batch1:
            old_digest = waiting['definition_digest']
            revised = json.loads((output / 'document/workflow.json').read_text())
            revised['definition_version'] = '2'
            revised_path = output / 'document-v2.json'
            revised_path.write_text(json.dumps(revised))
            artifact_path = output / 'document-v2.artifact.json'
            package = dev('version-package', 'package', revised_path, artifact_path, '--remote')
            policy_path = state / 'promotion-policy.json'
            policy_path.write_text(json.dumps({'schema_version': 1, 'target': project,
                'registry_directory': str(state / 'workflows'), 'approved': [{
                    'artifact_digest': package['artifact_digest'], 'receipt_ref': 'owned-fixture-review',
                    'expires_at_unix_ms': int(time.time() * 1000) + 60000}]}))
            env['LOOM_PROMOTION_POLICY_FILE'] = str(policy_path)
            assert dev('version-promote', 'promote', artifact_path)['state'] == 'staged'
            assert dev('version-promote-replay', 'promote', artifact_path)['state'] == 'staged'
            assert dev('version-deploy', 'deploy', artifact_path)['state'] == 'active'
            assert dev('version-deploy-replay', 'deploy', artifact_path)['state'] == 'active'
            waiting = await_status(runs['document'], 'waiting_for_approval')
            assert waiting['definition_digest'] == old_digest
            entries = dev('version-catalogue', 'discover', '--remote')['entries']
            assert any(e.get('kind') == 'workflow' and e['name'] == revised['name'] and e['version'] == '2'
                       and e['definition_digest'] == package['definition_digest'] for e in entries)
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline:
                snapshot = get(runs['agentic'])
                if any(step['status'] == 'waiting_signal' for step in snapshot['steps']):
                    break
                assert snapshot['status'] not in ['failed', 'suspended', 'cancelled'], snapshot
                time.sleep(.2)
            else:
                raise RuntimeError('agentic signal wait not reached')
            signal_args = output / 'signal-command.json'
            signal_args.write_text(json.dumps({'path': {'id': runs['agentic']}, 'body': {
                'command_id': 'batch1-signal', 'expected_revision': snapshot['revision'],
                'step_id': 'review', 'signal_name': 'reviewed', 'value': {'approved': True}}}))
            signal = call('agentic-signal', [sys.executable, 'scripts/loom.py', 'call', 'loom_api_signal', str(signal_args)], parse=True)
            assert signal == call('agentic-signal-replay', [sys.executable, 'scripts/loom.py', 'call', 'loom_api_signal', str(signal_args)], parse=True)
            agentic_waiting = await_status(runs['agentic'], 'waiting_for_approval')
            assert next(s for s in agentic_waiting['steps'] if s['id'] == 'repair')['output'] == {'passed': True}
            assert next(s for s in agentic_waiting['steps'] if s['id'] == 'publish')['attempts'] == []
            assert dev('agentic-diagnose', 'diagnose', runs['agentic'])['actions_performed'] == []
        publish = next(s for s in waiting['steps'] if s['id']=='publish')
        assert publish['attempts'] == []
        # A person approves in the dashboard; this is the same decision over the API.
        approver = next(line.split()[2] for line in (state/'access/users').read_text().splitlines()
                        if not line.startswith('#'))
        def approve(run):
            snapshot = get(run)
            gate = next(s for s in snapshot['steps'] if s['id'] == 'approve')['gate']
            body = {key: gate[key] for key in ('gate_id', 'candidate_digest', 'evidence_digest', 'policy_version')}
            body.update(command_id='af1-approve', expected_revision=snapshot['revision'], decision='approve',
                        receipt_ref='owned-fixture-review')
            def decide():
                request = urllib.request.Request(env['LOOM_URL']+'/v1/runs/'+run+'/gate-decisions', json.dumps(body).encode(),
                    {'Authorization': 'Bearer '+approver, 'Content-Type': 'application/json'})
                with urllib.request.urlopen(request, timeout=10) as response:
                    return json.load(response)
            assert decide() == decide()
            await_status(run, 'completed')
        approve(runs['document'])
        if args.batch1:
            approve(runs['agentic'])
        receipts = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in (state/'worker/effects').glob('*.json')}
        assert len(receipts) == (12 if args.batch1 else 6)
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
                      cases={key: 'passed' for key in (['E1', 'E2', 'E3', 'E4', 'E5', 'E6'] if args.batch1 else ['E1', 'E2', 'E3', 'E4'])},
                      deterministic_case_completion_rate=1.0,
                      repairs_by_case={'E1': 0, 'E2': 1, 'E3': 1, 'E4': 0},
                      fixture_policy_decisions=3 if args.batch1 else 1, evaluator_rescues=0)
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
