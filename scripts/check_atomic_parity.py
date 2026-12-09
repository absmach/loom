#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Execute reviewed recordings through Atomic legacy and Loom paths on owned databases."""
import argparse
import copy
import hashlib
import json
from pathlib import Path
import subprocess
import sys
from atomic_parity import load, compare, PROFILE
from check_atomic_shadow import ROOT, digest, ATOMIC_SOURCES


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('manifest', type=Path)
    p.add_argument('--atomic', type=Path, default=ROOT.parent / 'atomic')
    p.add_argument('--output', required=True, type=Path)
    p.add_argument('--require-recorded', action='store_true')
    p.add_argument('--precommit', action='store_true')
    a = p.parse_args()
    a.output.mkdir(parents=True, exist_ok=False)
    report = {'schema_version': 1, 'execution_profile': PROFILE, 'result': 'failed',
              'production_cutover': False, 'real_history_parity': 'not_qualified',
              'external_provider_calls': 0, 'provider_cleanup': 'synthetic',
              'provider_cost': 'not_qualified', 'cases': []}
    try:
        intake, cases = load(a.manifest)
        report['corpus_sha256'] = intake['manifest_sha256']
        report['missing_recorded_scenarios'] = intake['missing_recorded_scenarios']
        prepared = a.output / 'prepared.json'
        prepared.write_text(json.dumps(cases))
        prepared.chmod(0o600)
        command = [sys.executable, str(ROOT / 'scripts/check_atomic_shadow.py'), '--atomic', str(a.atomic),
                   '--output', str(a.output / 'execution'), '--parity-input', str(prepared), '--parity-only']
        if a.precommit: command.append('--precommit')
        status = subprocess.run(command).returncode
        execution = json.loads((a.output / 'execution/report.json').read_text())
        report['execution'] = execution
        if status: raise ValueError('execution failed; see retained execution logs')
        observations = json.loads((a.output / 'execution/parity-observations.json').read_text())
        report['cases'] = compare(cases, observations)
        # Retain an executable capture of the observed legacy side. Provenance
        # is inherited, never upgraded merely because product code executed.
        captured = []
        for case, observation in zip(cases, observations):
            item = copy.deepcopy(case)
            item.pop('artifacts', None)
            prompts = json.loads((a.output / ('execution/parity-observations.json.' + case['id'] + '.legacy.prompts')).read_text())
            if len(prompts) != len(item['data']['model_tool_history']):
                continue  # An interrupted capture is not a complete recording.
            for call, prompt in zip(item['data']['model_tool_history'], prompts):
                call.pop('request_contains', None)
                call['prompt'] = prompt
            item['data']['legacy_observation'] = observation['legacy']
            captured.append(item)
        (a.output / 'captured-legacy.json').write_text(json.dumps({'cases': captured}, indent=2) + '\n')
        report['result'] = 'passed' if all(c['result'] == 'matched' for c in report['cases']) else 'different'
        if report['result'] == 'passed' and not report['missing_recorded_scenarios']:
            report['real_history_parity'] = 'matched_recordings_pending_provenance_review'
        if a.require_recorded and report['real_history_parity'] == 'not_qualified':
            report['result'] = 'incomplete'
        if digest(a.atomic.resolve(), ATOMIC_SOURCES) != execution['atomic_source_sha256']:
            raise ValueError('Atomic source changed after execution')
        report['observations_sha256'] = hashlib.sha256((a.output / 'execution/parity-observations.json').read_bytes()).hexdigest()
    except (ValueError, OSError, KeyError, TypeError, KeyboardInterrupt) as error:
        report.update(result='failed', error=str(error))
    finally:
        (a.output / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
        rows = [f"Atomic parity: {report['result']}", f"Real history: {report['real_history_parity']}"]
        for case in report['cases']:
            rows.append(f"{case['id']}: {case['result']} ({case['provenance']})")
            rows.extend('  ' + json.dumps(d) for d in case['differences'])
        if 'error' in report: rows.append(report['error'])
        (a.output / 'differences.txt').write_text('\n'.join(rows) + '\n')
    print(report['result'].upper(), a.output / 'report.json')
    return 0 if report['result'] == 'passed' else 1


if __name__ == '__main__': raise SystemExit(main())
