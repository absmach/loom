# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Contract fixtures only. Fake reviews here are never retained as qualification."""
import copy
from datetime import datetime, timezone, timedelta
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import atomic_acceptance_evidence as evidence
import atomic_parity as parity
import check_atomic_acceptance as acceptance
import test_atomic_acceptance


class EvidenceTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.now = datetime.now(timezone.utc)
        self.integration, self.release = test_atomic_acceptance.AcceptanceTest().reports()
        self.integration['loom_source_sha256'] = 'e' * 64
        self.identity = {key: acceptance.summarize(self.integration, self.release)[key]
                         for key in ('atomic_source_sha256', 'loom_source_sha256', 'image_id', 'dependency_pins')}
        self.identity.update(deployment_id='unit-test-only', runtime={
            'provider':'fixture', 'cluster':'fixture', 'namespace':'fixture', 'runtime_class':'fixture',
            'image_id':'sha256:' + 'f' * 64})
        self.data = {'schema_version':1, 'identity':self.identity,
                     'accounts':['11111111-1111-4111-8111-111111111111'], 'profile':'fixture',
                     'workflow_version':'2', 'max_jobs':2,
                     'expires_at':(self.now + timedelta(hours=1)).isoformat(), 'gates':{}}
        # Manufacture a format-complete recording contract in this temp directory
        # only. This models trusted operator input; it makes no provenance claim.
        fixtures = Path(__file__).parent / 'parity/capture.json'
        capture = json.loads(fixtures.read_text())
        observed = json.loads((Path(__file__).parents[2] /
            'docs/internal/qualification/s7-cancellation/observations.json').read_text())
        for case, observation in zip(capture['cases'], observed):
            self.assertEqual(case['id'], observation['id'])
            case['provenance'] = {'kind':'recorded_legacy', 'source_revision':'unit-test-only',
                                 'capture_ref':'manufactured-in-unit-test', 'sanitization_review_ref':'unit-test'}
            case['data']['legacy_observation'] = observation['legacy']
            for call in case['data']['model_tool_history']:
                call.pop('request_contains', None)
                call['prompt'] = 'Unit test exact prompt'
                call['events'] = [{'type':'text','part':{'text':call['reply']}}]
        source = self.root / 'test-capture.json'
        source.write_text(json.dumps(capture))
        manifest = parity.export(source, self.root / 'corpus', {})
        intake, cases = parity.load(manifest)
        observations = self.write('observations.json', observed)
        parity_report = {'result':'passed', 'execution':self.integration,
                         'corpus_sha256':intake['manifest_sha256'],
                         'observations_sha256':observations['sha256'], 'cases':parity.compare(cases, observed)}
        self.gate('real_history_parity', parity_report, corpus=self.ref(manifest), observations=observations)
        cleanup = {'result':'passed', 'identity':self.identity, 'observed_at':self.now.isoformat(),
                   'provenance':'provider_observation', 'fresh_vm_receipt':True, 'scenarios':{}}
        for name in evidence.CLEANUP_SCENARIOS:
            state = {'missing_is_unknown':'unknown', 'repeat_creation_refused':'creation_refused'}.get(name, 'stopped')
            receipt = {'session_id':name, 'runtime':self.identity['runtime'], 'state':state,
                       'creation_fenced':True, 'provider_receipt':'test-only'}
            cleanup['scenarios'][name] = {'result':'passed','session_id':name,
                                          'evidence':self.write(name + '.json', receipt)}
        self.gate('real_provider_cleanup', cleanup)
        cost = {'result':'passed', 'identity':self.identity, 'observed_at':self.now.isoformat(),
                'provenance':'provider_receipts', 'fresh_vm_settlement':True, 'held_reservations':0,
                'pricing_caught_up':True, 'calls':[]}
        for name in evidence.COST_SCENARIOS:
            zero = name == 'no_start_zero'
            usage = {'input_tokens':0 if zero else 10, 'output_tokens':0 if zero else 5}
            amount = '0' if zero else '0.000100'
            receipt = {'call_id':name,'runtime':self.identity['runtime'], 'currency':'USD',
                       'usage':usage,'cost':amount,'provenance':'durable_no_start' if zero else 'actual_provider',
                       'provider_receipt':'test-only'}
            cost['calls'].append({'call_id':name,'scenarios':[name], 'pricing_revision':'test-price',
                                 'currency':'USD','credits_released':True,'settlement_count':1,
                                 'gateway_usage':usage, 'gateway_cost':amount, 'billed_credits':amount,
                                 'expected_credits':amount,'receipt':self.write('cost-' + name + '.json', receipt)})
        self.gate('real_provider_cost', cost)

    def ref(self, path):
        body = path.read_bytes()
        return {'path':str(path.relative_to(self.root)), 'size_bytes':len(body),
                'sha256':hashlib.sha256(body).hexdigest()}

    def write(self, name, value):
        path = self.root / name
        path.write_text(json.dumps(value))
        return self.ref(path)

    def gate(self, name, report, **refs):
        ref = self.write(name + '.json', report)
        review = {'schema_version':1, 'decision':'accepted', 'gate':name, 'report_sha256':ref['sha256'],
                  'identity':self.identity,'reviewer':'unit-test-only','provenance_ref':'unit-test-only',
                  'reviewed_at':self.now.isoformat()}
        self.data['gates'][name] = dict(report=ref, review=self.write(name + '-review.json', review), **refs)

    def result(self):
        path = self.root / 'package.json'
        path.write_text(json.dumps(self.data))
        return acceptance.summarize(self.integration, self.release, path, self.now)

    def mutate_report(self, name, change):
        entry = self.data['gates'][name]
        report = json.loads((self.root / entry['report']['path']).read_text())
        change(report)
        self.gate(name, report, **{k:v for k,v in entry.items() if k not in ('report','review')})

    def test_complete_contract_separates_activation_from_retirement(self):
        result = self.result()
        self.assertTrue(result['activation_ready'], result['qualification_issues'])
        self.assertFalse(result['production_cutover'])
        self.assertFalse(result['legacy_retirement_ready'])
        self.assertEqual(set(result['blockers']), {'legacy_callers','production_drain'})

    def test_identity_scope_expiry_and_missing_gates_fail_closed(self):
        original = copy.deepcopy(self.data)
        for change in [lambda: self.data['identity'].update(deployment_id='different'),
                       lambda: self.data.update(accounts=self.data['accounts'] * 2),
                       lambda: self.data.update(expires_at=self.now.isoformat()),
                       lambda: self.data.update(max_jobs=True),
                       lambda: self.data['gates'].pop('real_provider_cleanup')]:
            self.data = copy.deepcopy(original)
            change()
            self.assertFalse(self.result()['activation_ready'])

    def test_stale_review_and_artifact_tampering_fail_closed(self):
        ref = self.data['gates']['real_provider_cost']['review']
        review = json.loads((self.root / ref['path']).read_text())
        review['reviewed_at'] = (self.now - timedelta(days=8)).isoformat()
        self.data['gates']['real_provider_cost']['review'] = self.write(ref['path'], review)
        self.assertFalse(self.result()['activation_ready'])
        (self.root / 'real_provider_cleanup.json').write_text('{}')
        self.assertFalse(self.result()['activation_ready'])

    def test_synthetic_or_different_parity_cannot_qualify(self):
        self.mutate_report('real_history_parity', lambda r: r['execution'].update(atomic_client='local'))
        self.assertFalse(self.result()['activation_ready'])

    def test_synthetic_corpus_cannot_be_upgraded_by_a_review(self):
        entry = self.data['gates']['real_history_parity']
        manifest = self.root / entry['corpus']['path']
        corpus = json.loads(manifest.read_text())
        for case in corpus['cases']:
            case['provenance']['kind'] = 'synthetic'
        manifest.write_text(json.dumps(corpus))
        entry['corpus'] = self.ref(manifest)
        self.mutate_report('real_history_parity', lambda r: r.update(corpus_sha256=entry['corpus']['sha256']))
        result = self.result()
        self.assertFalse(result['activation_ready'])
        self.assertIn('synthetic', result['qualification_issues'][0])

    def test_missing_provider_receipt_unknown_stop_or_usage_mismatch_fail_closed(self):
        name = 'real_provider_cleanup'
        entry = self.data['gates'][name]
        report = json.loads((self.root / entry['report']['path']).read_text())
        case = report['scenarios']['paused_writer']
        receipt = json.loads((self.root / case['evidence']['path']).read_text())
        receipt['state'] = 'unknown'
        case['evidence'] = self.write(case['evidence']['path'], receipt)
        self.gate(name, report)
        self.assertFalse(self.result()['activation_ready'])

    def test_cost_mismatch_and_duplicate_settlement_fail_closed(self):
        name = 'real_provider_cost'
        original = json.loads((self.root / self.data['gates'][name]['report']['path']).read_text())
        for key, value in [('gateway_cost','9'), ('billed_credits','9'), ('settlement_count',2),
                           ('credits_released',False), ('gateway_usage',{'input_tokens':999})]:
            report = copy.deepcopy(original)
            report['calls'][0][key] = value
            self.gate(name, report)
            self.assertFalse(self.result()['activation_ready'])

    def test_symlink_and_traversal_artifacts_are_rejected(self):
        entry = self.data['gates']['real_provider_cost']
        original = entry['report']
        for name in ['../escape.json','/tmp/escape.json']:
            entry['report'] = dict(original, path=name)
            self.assertFalse(self.result()['activation_ready'])
        (self.root / 'linked.json').symlink_to(self.root / original['path'])
        entry['report'] = dict(original, path='linked.json')
        self.assertFalse(self.result()['activation_ready'])


if __name__ == '__main__': unittest.main()
