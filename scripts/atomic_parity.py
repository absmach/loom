# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Data-only corpus preparation and semantic comparison for Atomic parity.

No corpus value is interpreted as code, a module name, or a shell command.
Source and command observations are replay inputs, never verdicts.
"""
import hashlib
import base64
import json
import re
from pathlib import Path, PurePosixPath
from check_atomic_corpus import validate, require

PROFILE = 'atomic-boundary-v1'
MAX_FILES = 2000
MAX_TEXT = 4 * 1024 * 1024
SCENARIOS = {'verified_generation', 'repair_success', 'repair_exhaustion', 'no_changes',
             'resumed_conversation', 'preview_cache', 'publication_success',
             'publication_rejected', 'rollback_success', 'restore_success', 'cancelled'}


def read_json(path):
    def unique(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, 'duplicate JSON key: ' + key)
            result[key] = value
        return result
    return json.loads(Path(path).read_text(), object_pairs_hook=unique)


def relative(name):
    require(isinstance(name, str) and bool(name), 'file path required')
    p = PurePosixPath(name)
    require(not p.is_absolute() and str(p) == name and '\\' not in name
            and not any(x in {'.', '..', '.git', 'node_modules'} for x in p.parts)
            and not any(ord(x) < 32 for x in name), 'unsafe workspace path')
    require(not any(x == '.env' or x.startswith('.env.') for x in p.parts), 'credential file refused')
    require(name not in {'.atomic/fence', '.atomic/runtime.json'}, 'host authority file refused')
    return name


def files(value, *, deletions=False):
    require(isinstance(value, dict) and len(value) <= MAX_FILES, 'invalid workspace files')
    for name, body in value.items():
        relative(name)
        require((deletions and body is None) or (isinstance(body, str) and len(body.encode()) <= MAX_TEXT),
                'workspace entries must be bounded UTF-8 text')
    return value


def conversation(value):
    require(isinstance(value, dict) and set(value) <= {'opencode.db', 'opencode.db-wal', 'opencode.db-shm'}, 'invalid conversation checkpoint')
    for content in value.values():
        require(isinstance(content, str) and len(content) <= MAX_TEXT, 'invalid conversation bytes')
        try:
            base64.b64decode(content, validate=True)
        except ValueError as error:
            raise ValueError('invalid conversation encoding') from error
    return value


def validate_case(case):
    require(isinstance(case.get('id'), str) and re.fullmatch(r'[a-zA-Z0-9_-]{1,80}', case['id']), 'invalid capture id')
    require(case.get('execution_profile') == PROFILE, 'unsupported execution profile')
    data = case['data']
    inp = data['input']
    require(isinstance(inp, dict) and inp.get('mode') in {'build', 'plan'}, 'invalid generation mode')
    require(isinstance(inp.get('prompt'), str) and 0 < len(inp['prompt']) <= 32000, 'invalid prompt')
    require(set(inp) <= {'prompt', 'mode', 'require_changes', 'actions', 'cancel_before_dispatch', 'follow_up'}, 'unsupported input field')
    require(inp.get('follow_up') is None or isinstance(inp['follow_up'], str), 'invalid follow-up')
    require(type(inp.get('require_changes', False)) is bool, 'invalid require_changes')
    require(type(inp.get('cancel_before_dispatch', False)) is bool, 'invalid cancellation')
    actions = inp.get('actions', [])
    require(isinstance(actions, list) and len(actions) <= 8 and all(x in {'publish', 'reject_publication', 'restore', 'rollback', 'preview_cache'} for x in actions), 'unsupported action')
    tags = set(case['scenarios'])
    for tag, action in {'publication_success': 'publish', 'publication_rejected': 'reject_publication',
                        'rollback_success': 'rollback', 'restore_success': 'restore', 'preview_cache': 'preview_cache'}.items():
        require(tag not in tags or action in actions, 'scenario has no matching product action: ' + tag)
    require(('cancelled' in tags) == inp.get('cancel_before_dispatch', False), 'cancellation scenario/input mismatch')
    files(data['workspace_before']); files(data['workspace_after'])
    history = data['model_tool_history']
    require(isinstance(history, list) and len(history) <= 16, 'invalid model/tool history')
    for call in history:
        require(isinstance(call, dict) and set(call) <= {'prompt', 'request_contains', 'reply', 'files', 'session_id', 'resume_session_id', 'usage', 'conversation_before', 'conversation_after', 'events'}, 'invalid model call')
        require(isinstance(call.get('reply'), str), 'recorded reply missing')
        files(call.get('files', {}), deletions=True)
        conversation(call.get('conversation_before', {}))
        conversation(call.get('conversation_after', {}))
        if 'events' in call:
            require(isinstance(call['events'], list) and 0 < len(call['events']) <= 10000
                    and all(isinstance(e, dict) for e in call['events']), 'invalid backend events')
            texts = [e.get('part', {}).get('text') for e in call['events'] if e.get('type') == 'text']
            require(texts and texts[-1] == call['reply'], 'backend events conflict with recorded reply')
        if case['provenance']['kind'] == 'recorded_legacy':
            require('events' in call and 'conversation_before' in call and 'conversation_after' in call,
                    'recorded calls require raw backend events and conversation checkpoints')
        for field in ('session_id', 'resume_session_id'):
            require(call.get(field) is None or isinstance(call[field], str), 'invalid session identity')
        require(isinstance(call.get('prompt'), str) or (case['provenance']['kind'] == 'synthetic' and isinstance(call.get('request_contains'), str)), 'exact prompt required for recorded history')
        usage = call.get('usage')
        require(isinstance(usage, dict) and set(usage) == {'input_tokens', 'output_tokens'}, 'missing call usage')
        require(all(type(v) is int and v >= 0 for v in usage.values()), 'invalid call usage')
    checks = data['verification']
    require(isinstance(checks, list) and len(checks) <= 32, 'invalid verification observations')
    for check in checks:
        require(isinstance(check, dict) and set(check) == {'argv', 'status', 'output', 'files'}, 'invalid command observation')
        require(isinstance(check['argv'], list) and check['argv'] and all(isinstance(v, str) for v in check['argv']), 'invalid argv')
        require(type(check['status']) is int and 0 <= check['status'] <= 255 and isinstance(check['output'], str), 'invalid command result')
        files(check['files'])
    require(isinstance(data['legacy_observation'], dict), 'legacy observation must be an object')
    require(data['provider_usage'] == [x['usage'] for x in history], 'provider usage conflicts with model history')
    if 'resumed_conversation' in case['scenarios']:
        require(bool(inp.get('follow_up')), 'resumption needs a follow-up turn')
        conversation(data['conversation_before'])
        conversation(data['conversation_after'])
    return case


def load(manifest):
    intake = validate(manifest)
    raw = read_json(manifest)
    cases = []
    for c in raw['cases']:
        data = {}
        for name, ref in c['artifacts'].items():
            path = Path(manifest).parent / ref['path']
            body = path.read_bytes()
            require(hashlib.sha256(body).hexdigest() == ref['sha256'], 'artifact changed during intake')
            data[name] = read_json(path)
        cases.append(validate_case(dict(c, data=data)))
    return intake, cases


def differences(expected, actual, path=''):
    """Exact semantic fields; no broad UUID/timestamp stripping that can hide drift."""
    if type(expected) is not type(actual):
        return [{'path': path or '/', 'expected': expected, 'actual': actual}]
    if isinstance(expected, dict):
        result = []
        for key in sorted(expected.keys() | actual.keys()):
            where = path + '/' + key.replace('~', '~0').replace('/', '~1')
            if key not in expected or key not in actual:
                result.append({'path': where, 'expected': expected.get(key), 'actual': actual.get(key), 'missing': 'expected' if key not in expected else 'actual'})
            else:
                result.extend(differences(expected[key], actual[key], where))
        return result
    if isinstance(expected, list):
        if len(expected) != len(actual):
            return [{'path': path, 'expected_length': len(expected), 'actual_length': len(actual)}]
        return [d for n, (a, b) in enumerate(zip(expected, actual)) for d in differences(a, b, path + '/' + str(n))]
    return [] if expected == actual else [{'path': path or '/', 'expected': expected, 'actual': actual}]


def compare(cases, observations):
    require(isinstance(observations, list), 'missing execution observations')
    require(len(observations) == len(cases), 'execution case count mismatch')
    result = []
    for case, observed in zip(cases, observations):
        require(observed.get('id') == case['id'], 'execution case identity mismatch')
        legacy, loom = observed['legacy'], observed['loom']
        diffs = differences(legacy, loom)
        # The recorded oracle is checked independently of agreement between paths.
        oracle = case['data']['legacy_observation']
        if oracle:
            diffs += [dict(d, comparison='recorded_legacy') for d in differences(oracle, legacy)]
        else:
            require(case['provenance']['kind'] == 'synthetic', 'recorded legacy verdict missing')
        for owner, value in [('legacy', legacy), ('loom', loom)]:
            diffs += [dict(d, comparison=owner + '_workspace') for d in differences(case['data']['workspace_after'], value['workspace'])]
            if value['remaining_calls'] or value['remaining_checks'] or value['replay_errors']:
                diffs.append({'path': '/' + owner + '/replay', 'error': 'unconsumed or conflicting recording'})
            diffs += [dict(d, comparison=owner + '_scenario') for d in scenario_differences(case, value)]
        result.append({'id': case['id'], 'provenance': case['provenance']['kind'],
                       'scenarios': case['scenarios'], 'result': 'different' if diffs else 'matched',
                       'differences': diffs})
    return result


def scenario_differences(case, value):
    tags = set(case['scenarios'])
    expected = {}
    if tags & {'verified_generation', 'repair_success', 'resumed_conversation', 'publication_success', 'restore_success'}:
        expected.update(state='succeeded', preview_status='verified')
    if 'repair_exhaustion' in tags:
        expected.update(state='failed', preview_status='failed', version_count=1)
    if 'no_changes' in tags:
        expected.update(state='succeeded', version_count=1)
    if 'cancelled' in tags:
        expected.update(state='cancelled', version_count=1, usage=[])
    if 'resumed_conversation' in tags:
        expected['conversation'] = case['data']['conversation_after']
    result = differences(expected, {k: value.get(k) for k in expected})
    for action in value['actions']:
        if action['action'] == 'reject_publication':
            if 'rejected' not in action and action.get('state') != 'failed':
                result.append({'path': '/actions/reject_publication', 'error': 'publication was not rejected'})
        elif action['action'] == 'preview_cache':
            if action.get('synchronized') is not True or action.get('source_matches') is not True:
                result.append({'path': '/actions/preview_cache', 'error': 'cache not aligned to restored source'})
        elif action.get('state') != 'succeeded' or action.get('target_matches') is not True:
            result.append({'path': '/actions/' + action['action'], 'error': 'effect target or terminal state differs'})
    return result


def export(source, destination, replacements):
    """Package a reviewed capture with explicit literal sanitization before hashing."""
    raw = read_json(source)
    require(isinstance(replacements, dict) and all(isinstance(k, str) and k and isinstance(v, str) for k,v in replacements.items()), 'invalid replacements')
    def sanitize(value):
        if isinstance(value, str):
            for old in sorted(replacements, key=len, reverse=True):
                value = value.replace(old, replacements[old])
            return value
        if isinstance(value, list): return [sanitize(x) for x in value]
        if isinstance(value, dict):
            pairs = [(sanitize(k), sanitize(v)) for k, v in value.items()]
            require(len({k for k,v in pairs}) == len(pairs), 'sanitization key collision')
            return dict(pairs)
        return value
    # Identity/review metadata must not be rewritten by a payload sanitizer.
    require(isinstance(raw.get('cases'), list) and 0 < len(raw['cases']) <= 100, 'invalid capture cases')
    prepared = []
    for c in raw['cases']:
        require(isinstance(c.get('id'), str) and re.fullmatch(r'[a-zA-Z0-9_-]{1,80}', c['id']), 'invalid capture id')
        prepared.append(validate_case(dict(c, data=sanitize(c['data']))))
    require(len({x['id'] for x in prepared}) == len(prepared), 'duplicate capture id')
    destination = Path(destination)
    destination.mkdir(parents=True, exist_ok=False, mode=0o700)
    manifest = {'schema_version': 1, 'cases': []}
    try:
        for c in prepared:
            refs = {}
            for name, value in c['data'].items():
                require(re.fullmatch(r'[a-z_]+', name) is not None, 'invalid artifact name')
                path = c['id'] + '/' + name + '.json'
                body = (json.dumps(value, sort_keys=True, indent=2) + '\n').encode()
                target = destination / path
                target.parent.mkdir(exist_ok=True)
                target.write_bytes(body)
                refs[name] = {'path': path, 'size_bytes': len(body), 'sha256': hashlib.sha256(body).hexdigest()}
            manifest['cases'].append({k: c[k] for k in ('id', 'scenarios', 'provenance', 'execution_profile')} | {'artifacts': refs})
        path = destination / 'manifest.json'
        path.write_text(json.dumps(manifest, indent=2) + '\n')
        load(path)
        return path
    except Exception:
        # Never leave an apparently usable manifest after a partial export.
        (destination / 'manifest.json').unlink(missing_ok=True)
        raise
