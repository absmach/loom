# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

import copy
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import atomic_parity as parity


class ParityTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        fixture = Path(__file__).parent / 'parity/capture.json'
        self.capture = json.loads(fixture.read_text())
        self.capture['cases'] = [next(c for c in self.capture['cases'] if c['id'] == 'verified')]
        self.source = self.root / 'capture.json'

    def export(self, replacements=None):
        self.source.write_text(json.dumps(self.capture))
        return parity.export(self.source, self.root / 'corpus', replacements or {})

    def observation(self, case):
        return {'workspace': case['data']['workspace_after'], 'remaining_calls': 0,
                'remaining_checks': 0, 'replay_errors': [], 'actions': [],
                'state': 'succeeded', 'preview_status': 'verified'}

    def test_export_sanitizes_before_hashing_and_retains_provenance(self):
        case = self.capture['cases'][0]
        case['data']['input']['prompt'] = 'Build private customer name'
        manifest = self.export({'private customer name': '[customer]'})
        intake, cases = parity.load(manifest)
        self.assertEqual(cases[0]['data']['input']['prompt'], 'Build [customer]')
        self.assertEqual(cases[0]['provenance'], case['provenance'])
        self.assertTrue(intake['missing_recorded_scenarios'])
        self.assertNotIn('private customer name', ''.join(p.read_text() for p in manifest.parent.rglob('*.json')))

    def test_recorded_history_cannot_use_synthetic_prompt_matcher(self):
        self.capture['cases'][0]['provenance']['kind'] = 'recorded_legacy'
        with self.assertRaises(ValueError): self.export()

    def test_conflicting_usage_refused(self):
        self.capture['cases'][0]['data']['provider_usage'][0]['input_tokens'] += 1
        with self.assertRaisesRegex(ValueError, 'usage conflicts'): self.export()

    def test_unsafe_files_and_credential_files_refused(self):
        for path in ['../outside', '.git/config', 'x/.env', '/absolute', 'x\\y', './source']:
            with self.subTest(path=path), self.assertRaises(ValueError):
                parity.files({path: 'data'})

    def test_invalid_conversation_and_duplicate_json_keys_refused(self):
        with self.assertRaises(ValueError): parity.conversation({'auth.json': 'eA=='})
        with self.assertRaises(ValueError): parity.conversation({'opencode.db': 'not base64'})
        self.source.write_text('{"cases":[],"cases":[]}')
        with self.assertRaisesRegex(ValueError, 'duplicate'): parity.read_json(self.source)

    def test_capture_overwrite_and_sanitization_collision_refused(self):
        self.export()
        with self.assertRaises(FileExistsError): parity.export(self.source, self.root / 'corpus', {})
        self.capture['cases'][0]['data']['workspace_before'] = {'a': 'one', 'b': 'two'}
        self.source.write_text(json.dumps(self.capture))
        with self.assertRaisesRegex(ValueError, 'collision'):
            parity.export(self.source, self.root / 'collision', {'a': 'b'})

    def test_comparator_detects_effects_missing_recordings_and_common_wrong_answer(self):
        case = self.capture['cases'][0]
        good = self.observation(case)
        observed = [{'id': case['id'], 'legacy': good, 'loom': copy.deepcopy(good)}]
        self.assertEqual(parity.compare([case], observed)[0]['result'], 'matched')
        observed[0]['loom']['remaining_calls'] = 1
        self.assertEqual(parity.compare([case], observed)[0]['result'], 'different')
        observed[0]['loom'] = copy.deepcopy(good)
        for owner in ('legacy', 'loom'):
            observed[0][owner]['state'] = 'failed'
        self.assertEqual(parity.compare([case], observed)[0]['result'], 'different')

    def test_recorded_oracle_is_independent_of_cross_path_agreement(self):
        case = self.capture['cases'][0]
        good = self.observation(case)
        case['data']['legacy_observation'] = dict(good, version_count=2)
        observed = [{'id': case['id'], 'legacy': good, 'loom': good}]
        result = parity.compare([case], observed)[0]
        self.assertEqual(result['result'], 'different')
        self.assertTrue(any(d.get('comparison') == 'recorded_legacy' for d in result['differences']))

    def test_changed_case_identity_and_artifacts_fail_closed(self):
        manifest = self.export()
        _, cases = parity.load(manifest)
        case = cases[0]
        good = self.observation(case)
        with self.assertRaisesRegex(ValueError, 'identity'):
            parity.compare(cases, [{'id':'other','legacy':good,'loom':good}])
        artifact = manifest.parent / case['artifacts']['input']['path']
        artifact.write_text('{}')
        with self.assertRaises(ValueError): parity.load(manifest)


if __name__ == '__main__': unittest.main()
