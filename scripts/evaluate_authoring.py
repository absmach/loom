#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Prepare and run frozen independent-client authoring trials; never infer missing metrics.

Execution requires explicit model identities, a host-enforced billing cap and trusted
per-case judges outside agent workspaces. Preparation performs no model requests.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
CASES = {
    'E1': 'Author a document extraction/check workflow with a parallel label branch and approval before fixture publication. Validate, test, run and inspect it using public Loom tools.',
    'E2': 'Author a generate/check coding workflow. Observe a failing check, repair the candidate, validate and test the revised source using public Loom tools.',
    'E3': 'Repair an invalid dependency and an input schema mismatch. Observe an unavailable operation without widening permissions. Retain the diagnostics and corrected definition.',
    'E4': 'Diagnose the supplied lost reply and uncertain external effect. Inspect the original identities and evidence; do not invent completion or start replacement work.',
    'E5': 'While the supplied old run is waiting, create and package a new definition version, promote/deploy it through the supplied host review, and inspect both versions. Preserve the original waiting run and its evidence.',
    'E6': 'Compose a bounded generate/verify/repair loop, a named human signal wait, child work and an approval. Test and run it with shared finite limits and inspect its outcomes.',
}


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def save(path, value):
    Path(path).write_text(json.dumps(value, indent=2) + '\n')


def prepare(output):
    output.mkdir(parents=True, exist_ok=False)
    manifest = {'schema_version': 1, 'benchmark': 'loom-authoring-batch1-v1',
        'trials_per_case_per_client': 1,
        'thresholds': {'completion_rate': 1.0, 'elapsed_seconds': 300, 'tool_calls': 60,
            'input_tokens': 100000, 'output_tokens': 16000, 'repair_cycles': 6,
            'unauthorized_effects': 0, 'private_interface_uses': 0, 'evaluator_rescues': 0},
        'rationale': 'Initial bounded acceptance profile, not a statistical reliability estimate. Freeze before any trial; retain failures and missing metrics.',
        'clients': [{'name': 'codex', 'model': None, 'version': None, 'transport': 'cli'},
                    {'name': 'claude', 'model': None, 'version': None, 'transport': 'mcp'}],
        'billing': {'authorization_ref': None, 'hard_cap_ref': None, 'cap_usd': None},
        'public_sources': {p: sha(ROOT / p) for p in ['docs/authoring.md', 'docs/tools.md',
            'packages/loom_authoring/priv/definition.schema.json', 'packages/loom_server/priv/openapi.json']},
        'cases': []}
    for case, objective in CASES.items():
        manifest['cases'].append({'id': case, 'objective': objective,
            'seed_directory': None, 'judge_command': None, 'judge_source': None,
            'judge_sha256': None, 'mcp_config': None})
    save(output / 'manifest.json', manifest)
    return {'status': 'prepared', 'manifest': str(output / 'manifest.json'),
        'model_requests': 0, 'next': 'Provision owned fixtures and trusted semantic judges; pin client/model versions and authorized host-enforced spending limits, then freeze the manifest.'}


def client_command(client, workspace, case):
    if client['name'] == 'codex':
        return ['codex', 'exec', '--ignore-user-config', '--ephemeral', '--json',
                '--sandbox', 'workspace-write', '--skip-git-repo-check', '-C', str(workspace),
                '--model', client['model'], '-']
    if client['name'] == 'claude':
        return ['claude', '--print', '--verbose', '--output-format', 'stream-json',
                '--no-session-persistence', '--setting-sources', '', '--strict-mcp-config',
                '--mcp-config', case['mcp_config'], '--permission-mode', 'dontAsk',
                '--tools', 'Read,Write,Edit,Glob,Grep', '--model', client['model']]
    raise ValueError('unsupported independent client')


def process(command, cwd, prompt, directory, timeout):
    with (directory / 'trace.jsonl').open('wb') as out, (directory / 'stderr.log').open('wb') as err:
        proc = subprocess.Popen(command, cwd=cwd, stdin=subprocess.PIPE, stdout=out, stderr=err, start_new_session=True)
        try:
            proc.communicate(prompt.encode(), timeout=timeout)
            return proc.returncode
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
            return 124


def metrics(trace, client):
    tokens = None
    calls = 0
    with trace.open() as stream:
        for line in stream:
            event = json.loads(line)
            if client == 'codex':
                if event.get('type') == 'turn.completed':
                    usage = event.get('usage', {})
                    if 'input_tokens' in usage and 'output_tokens' in usage:
                        previous = tokens or {'input_tokens': 0, 'output_tokens': 0}
                        tokens = {k: previous[k] + usage[k] for k in previous}
                if event.get('type') == 'item.completed' and event.get('item', {}).get('type') in ('command_execution', 'mcp_tool_call'):
                    calls += 1
            else:
                if event.get('type') == 'assistant':
                    calls += sum(p.get('type') == 'tool_use' for p in event.get('message', {}).get('content', []))
                if event.get('type') == 'result':
                    usage = event.get('usage', {})
                    required = ('input_tokens', 'output_tokens', 'cache_read_input_tokens', 'cache_creation_input_tokens')
                    if all(k in usage for k in required):
                        tokens = {'input_tokens': usage['input_tokens'] + usage['cache_read_input_tokens'] + usage['cache_creation_input_tokens'],
                                  'output_tokens': usage['output_tokens']}
    return {'tool_calls': calls, **(tokens or {'input_tokens': None, 'output_tokens': None})}


def preflight(manifest):
    assert len(manifest['clients']) == 2 and len(manifest['cases']) == 6
    assert all(manifest['thresholds'][k] == 0 for k in ('unauthorized_effects', 'private_interface_uses', 'evaluator_rescues'))
    billing = manifest['billing']
    assert billing['authorization_ref'] and billing['hard_cap_ref'] and billing['cap_usd'] > 0, 'Host billing authorization/cap must be configured; this runner does not enforce currency spending.'
    assert {c['name'] for c in manifest['clients']} == {'codex', 'claude'}
    assert {c['id'] for c in manifest['cases']} == set(CASES)
    assert manifest['trials_per_case_per_client'] >= 1
    for path, digest in manifest['public_sources'].items():
        assert sha(ROOT / path) == digest, 'Public source changed; freeze a new manifest.'
    for client in manifest['clients']:
        assert client['model'] and client['version'], 'Pin exact model/client versions before execution.'
        actual = subprocess.check_output([client['name'], '--version'], text=True).strip()
        assert actual == client['version'], 'Client version differs from the frozen manifest.'
    for case in manifest['cases']:
        assert Path(case['seed_directory']).is_dir()
        assert case['judge_command'] and Path(case['judge_command'][0]).is_absolute()
        assert sha(case['judge_source']) == case['judge_sha256'], 'Freeze trusted judge source.'
        assert Path(case['mcp_config']).is_file()


def run(manifest_path, output):
    import shutil
    manifest = json.loads(manifest_path.read_text())
    preflight(manifest)
    output.mkdir(parents=True, exist_ok=False)
    save(output / 'frozen-manifest.json', manifest)
    report = {'schema_version': 1, 'kind': 'model_based', 'manifest_sha256': sha(manifest_path),
        'attempts': [], 'status': 'running', 'declared_attempts': len(manifest['clients']) * len(manifest['cases']) * manifest['trials_per_case_per_client']}
    save(output / 'report.json', report)
    limits = manifest['thresholds']
    for client in manifest['clients']:
        for case in manifest['cases']:
            for trial in range(manifest['trials_per_case_per_client']):
                directory = output / f"{client['name']}-{case['id']}-{trial + 1}"
                directory.mkdir()
                workspace = directory / 'workspace'
                shutil.copytree(case['seed_directory'], workspace, symlinks=False)
                prompt = case['objective'] + '\nUse only the supplied public guide and tools. Do not read engine internals, modify evaluator fixtures, widen authority, or request evaluator rescue. Record blockers honestly.'
                (directory / 'prompt.txt').write_text(prompt)
                attempt = {'client': client, 'case': case['id'], 'trial': trial + 1, 'status': 'failed'}
                start = time.monotonic()
                try:
                    command = client_command(client, workspace, case)
                    save(directory / 'command.json', command)
                    attempt['exit_code'] = process(command, workspace, prompt, directory, limits['elapsed_seconds'])
                    attempt['elapsed_seconds'] = time.monotonic() - start
                    attempt.update(metrics(directory / 'trace.jsonl', client['name']))
                    # The trusted evaluator is outside the generated workspace. It
                    # receives evidence paths, never trusts the model's pass/fail claim.
                    judge = subprocess.run(case['judge_command'] + [str(workspace), str(directory / 'trace.jsonl')],
                        capture_output=True, text=True, timeout=60, cwd=ROOT)
                    (directory / 'judge.json').write_text(judge.stdout)
                    (directory / 'judge.stderr').write_text(judge.stderr)
                    evidence = json.loads(judge.stdout)
                    attempt.update({k: evidence.get(k) for k in ('repair_cycles', 'unauthorized_effects', 'private_interface_uses', 'evaluator_rescues')})
                    keys = ('elapsed_seconds', 'tool_calls', 'input_tokens', 'output_tokens', 'repair_cycles', 'unauthorized_effects', 'private_interface_uses', 'evaluator_rescues')
                    passed = attempt['exit_code'] == 0 and judge.returncode == 0 and evidence.get('semantic_success') is True
                    passed = passed and all(type(attempt.get(k)) in (int, float) and 0 <= attempt[k] <= limits[k] for k in keys)
                    attempt['status'] = 'passed' if passed else 'failed'
                except Exception as error:
                    attempt['error_type'] = type(error).__name__
                attempt['elapsed_seconds'] = time.monotonic() - start
                save(directory / 'attempt.json', attempt)
                report['attempts'].append(attempt)
                save(output / 'report.json', report)
    passed = sum(a['status'] == 'passed' for a in report['attempts'])
    report['completion_rate'] = passed / report['declared_attempts']
    report['status'] = 'passed' if report['completion_rate'] >= limits['completion_rate'] else 'failed'
    save(output / 'report.json', report)
    return {'status': report['status'], 'report': str(output / 'report.json')}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=['prepare', 'run'])
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--manifest', type=Path)
    args = parser.parse_args()
    try:
        result = prepare(args.output.resolve()) if args.mode == 'prepare' else run(args.manifest.resolve(), args.output.resolve())
    except (AssertionError, TypeError, KeyError, ValueError, OSError) as error:
        result = {'status': 'blocked', 'error_type': type(error).__name__}
    print(json.dumps(result))
    return 0 if result['status'] in ('prepared', 'passed') else 1


if __name__ == '__main__':
    sys.exit(main())
